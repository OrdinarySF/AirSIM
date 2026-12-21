package com.airsim.phonecontrol;

import android.app.Service;
import android.content.Context;
import android.content.Intent;
import android.content.pm.ServiceInfo;
import android.os.IBinder;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.FileDescriptor;
import java.io.PrintWriter;
import java.net.URI;
import java.net.SocketTimeoutException;
import java.net.URLEncoder;
import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/** AVF-free foreground Agent: Relay registration, heartbeat and command execution. */
public final class StandaloneAgentService extends Service {
    private static final RelayEventQueue<String> CALL_EVENTS = new RelayEventQueue<>(RelayEgressGate.shared);
    private static final com.airsim.phonecontrol.ServiceStartGate START_GATE =
            new com.airsim.phonecontrol.ServiceStartGate();
    private static volatile StandaloneAgentService instance;
    private static final java.util.concurrent.atomic.AtomicBoolean manualHeartbeatRunning = new java.util.concurrent.atomic.AtomicBoolean();
    private final ExecutorService worker = Executors.newFixedThreadPool(3);
    private final RelayCommandRetryState smsTransport = new RelayCommandRetryState();
    private record SMSSnapshot(RelayCommandConfiguration.Snapshot<JSONObject> configuration, long epoch,
                               RelayEgressGate.Generation generation) {}
    // CallKit latency must not wait behind heartbeat/registration/command I/O.
    private final ExecutorService eventWorker = Executors.newSingleThreadExecutor();
    private final Object callEventLock = new Object();
    private final Set<String> completedCommands = new LinkedHashSet<>();
    private final NotificationUpdateGate notificationGate = new NotificationUpdateGate();
    private volatile boolean running;
    private StandaloneAgentStore store;
    private StandaloneRelayClient relay;
    private int syncedRegistrationHash;
    private final RelayRegistrationRecovery registrationRecovery = new RelayRegistrationRecovery();
    private final CloudCallRetryPolicy callEventRetry = new CloudCallRetryPolicy();
    private volatile long lastHeartbeat;
    private volatile long nextHeartbeatAttempt;
    private final CloudSMSUploader smsUploader = new CloudSMSUploader();
    private volatile CloudSMSDelivery smsDelivery;
    private long lastCommandPoll;
    private volatile StandaloneWebSocket commandSocket;
    private volatile boolean commandChannelConnected;
    private final RelayCommandRetryState commandRetry = new RelayCommandRetryState();
    private RelayCommandConfiguration<JSONObject> commandConfiguration;
    private final android.content.SharedPreferences.OnSharedPreferenceChangeListener commandPreferences =
            (preferences, key) -> smsSnapshot();

    private record Evidence(long epoch, long at) {}
    private volatile Evidence heartbeat, poll;
    private volatile long socketEpoch = -1;

    // In-memory evidence only. Disk timestamps can outlive a pairing or a process.
    record Link(boolean running, boolean heartbeat, boolean commands, SMSPushStatus smsPush) {}
    static Link link() {
        var service = instance;
        if (service == null || !service.running || service.commandConfiguration == null)
            return new Link(false, false, false, SMSPushStatus.UNKNOWN);
        var current = service.commandConfiguration.snapshot();
        if (current.scope() == null) return new Link(true, false, false, SMSPushStatus.UNKNOWN);
        long now = android.os.SystemClock.elapsedRealtime();
        var delivery = service.smsDelivery;
        return new Link(true, recent(service.heartbeat, current.epoch(), now, 150_000),
                (service.commandChannelConnected && service.socketEpoch == current.epoch())
                        || recent(service.poll, current.epoch(), now, 30_000),
                delivery == null ? SMSPushStatus.UNKNOWN : delivery.status(current.epoch()));
    }

    private static boolean recent(Evidence item, long epoch, long now, long ttl) {
        return item != null && item.epoch == epoch && now >= item.at && now - item.at < ttl;
    }

    public static void start(Context context) {
        if (!HostPreferences.ready()) return;
        try {
            START_GATE.request(() -> context.startForegroundService(
                    new Intent(context, StandaloneAgentService.class)) != null);
        } catch (RuntimeException error) { BridgeLog.error("standalone_agent_start_failed", error); }
    }

    /** Explicit user action; call off the UI thread. Never enables cloud or bypasses the gate. */
    static void sendManualHeartbeat() throws Exception {
        if (!manualHeartbeatRunning.compareAndSet(false, true))
            throw new IllegalStateException("心跳正在发送，请稍候");
        try { performManualHeartbeat(); }
        finally { manualHeartbeatRunning.set(false); }
    }

    private static void performManualHeartbeat() throws Exception {
        StandaloneAgentService active = instance;
        if (active == null || !active.running) throw new IllegalStateException("Agent 服务未运行，请返回首页启动后重试");
        var generation = RelayEgressGate.shared.generation();
        if (!generation.isCurrent()) throw new IllegalStateException("纯本地模式已开启，禁止发送云端心跳");
        var snapshot = active.commandConfiguration.snapshot();
        if (snapshot.scope() == null || !active.store.cloudEnabled())
            throw new IllegalStateException("云端未开启或尚未配对，请先检查云端配置");
        if (!HostProfile.PERSONAL) active.relay.postJSON(snapshot.registration(), "/v1/devices/register",
                RelayRegistrationPayload.forRelay(snapshot.registration()), 15_000, generation);
        if (!generation.isCurrent() || !active.commandConfiguration.isCurrent(snapshot))
            throw new IllegalStateException("连接配置已变更，请重新发送");
        try {
            active.sendHeartbeat(snapshot, generation);
            active.nextHeartbeatAttempt = 0;
        } catch (Exception error) {
            active.nextHeartbeatAttempt = android.os.SystemClock.elapsedRealtime()
                    + RelayHTTPException.heartbeatRetryDelay(error);
            throw error;
        }
        if (!generation.isCurrent() || !active.commandConfiguration.isCurrent(snapshot))
            throw new IllegalStateException("连接配置已变更，请重新自检");
        BridgeLog.info("standalone_manual_heartbeat_accepted");
    }

    static void clearPrivateEvents() {
        CALL_EVENTS.clear();
        var active = instance;
        if (active != null) {
            active.lastHeartbeat = 0;
            active.nextHeartbeatAttempt = 0;
            StandaloneWebSocket socket = active.commandSocket;
            if (socket != null) socket.close();
        }
    }

    static void enqueueCallEvent(Context context, String json) {
        if (HostProfile.PERSONAL) {
            try {
                String route = PrivateCloud.route(context, new StandaloneAgentStore(context).registration());
                json = new JSONObject(json).put("_route", route).toString();
            } catch (Exception unverified) { return; }
        }
        if (!CALL_EVENTS.add(json)) return;
        start(context);
        StandaloneAgentService active = instance;
        if (active != null) active.eventWorker.execute(active::flushCallEvents);
    }

    @Override public void onCreate() {
        super.onCreate();
        // Android starts the FGS promotion deadline when startForegroundService() returns.
        // Promote before any preference, disk, or Shizuku initialization can delay onCreate().
        startForeground(BridgeNotification.WATCHDOG_ID,
                BridgeNotification.startup(this, "内置 Agent 正在启动"),
                ServiceInfo.FOREGROUND_SERVICE_TYPE_REMOTE_MESSAGING);
        if (!HostPreferences.ready()) { stopSelf(); return; }
        store = new StandaloneAgentStore(this);
        relay = new StandaloneRelayClient(HostProfile.PERSONAL);
        running = true;
        instance = this;
        START_GATE.created(this);
        commandConfiguration = new RelayCommandConfiguration<>(store::registration, this::commandScope, commandRetry);
        HostPreferences.open(this, "standalone_agent").registerOnSharedPreferenceChangeListener(commandPreferences);
        ShizukuBridgeManager.get(this).ensureStarted();
        SimSlotJson.startSignals(this);
        SIMSlotObserver.start(this, () -> {
            SimSlotJson.startSignals(this);
            StandaloneAgentGateway.get(this).simSlotsChanged();
        });
        VoWLANGatewayService.start(this);
        worker.execute(this::loop);
        worker.execute(this::commandLoop);
        worker.execute(this::smsLoop);
        BridgeLog.info("standalone_agent_created");
    }

    @Override public int onStartCommand(Intent intent, int flags, int startId) { return running ? START_STICKY : START_NOT_STICKY; }
    @Override public IBinder onBind(Intent intent) { return null; }

    /**
     * {@code adb shell dumpsys activity service <this component> [simulate-unauthorized]} prints the
     * Relay re-registration state; the optional argument feeds one simulated Relay 401 for on-device
     * verification. Callers need the DUMP permission, so only adb/shell can reach it.
     */
    @Override protected void dump(FileDescriptor fd, PrintWriter writer, String[] args) {
        long now = android.os.SystemClock.elapsedRealtime();
        if (!HostProfile.PERSONAL && args != null && Arrays.asList(args).contains("simulate-unauthorized")) {
            registrationRecovery.onFailure(new RelayHTTPException(401, "simulated by dumpsys"), now);
        }
        writer.println("relay_recovery " + registrationRecovery.describe(now));
        if (args != null && Arrays.asList(args).contains("sms-preflight")) {
            writer.println("sms_preflight " + ShizukuBridgeManager.get(this).smsPreflight());
        }
        if (!HostProfile.PERSONAL && args != null && Arrays.asList(args).contains("sim-mapping")) {
            // Read-only diagnostics: never expose account keys, ICCIDs, numbers or messages.
            writer.println("sim_mapping caller=" + android.os.Binder.getCallingUid()
                    + " self=" + android.os.Process.myUid());
            long diagnosticIdentity = android.os.Binder.clearCallingIdentity();
            try {
                var slots = DefaultCallAccount.snapshot(this);
                writer.println("sim_mapping count=" + slots.accounts().size() + " readable=" + slots.error().isEmpty());
                for (int index = 0; index < slots.accounts().size(); index++) {
                    var account = slots.accounts().get(index);
                    writer.println("sim_mapping index=" + index + " slot=" + account.slotIndex()
                            + " subscription=" + account.subscriptionId());
                    if (android.os.Build.VERSION.SDK_INT >= 30) {
                        try {
                            var telephony = getSystemService(android.telephony.TelephonyManager.class);
                            writer.println("sim_mapping direct_subscription="
                                    + (telephony == null ? -1 : telephony.getSubscriptionId(account.handle())));
                        } catch (RuntimeException error) {
                            writer.println("sim_mapping direct_error=" + error.getClass().getSimpleName());
                            String reason = String.valueOf(error.getMessage());
                            writer.println("sim_mapping privileged_required=" + reason.contains("READ_PRIVILEGED_PHONE_STATE")
                                    + " phone_state_required=" + reason.contains("READ_PHONE_STATE")
                                    + " attribution_mismatch=" + (reason.contains("does not belong") || reason.contains("callingPackage")));

                        }
                    }
                }
            } finally { android.os.Binder.restoreCallingIdentity(diagnosticIdentity); }
        }
    }

    private void loop() {
        int failures = 0;
        while (running) {
            try {
                SMSInboxScanner.scanIfDue(this);
                var snapshot = commandConfiguration.snapshot();
                JSONObject registration = snapshot.registration();
                if (registration == null || !store.cloudEnabled()) {
                    update(registration == null ? "内置 Agent 在线 · 等待 iPhone 配对" : "内置 Agent 在线 · 云端已关闭");
                    Thread.sleep(2_000);
                    continue;
                }
                syncRegistration(registration);
                long now = System.currentTimeMillis();
                // 120s remains inside the 150s cloud-online window and cuts
                // Relay heartbeat/observability churn on weak cellular links.
                if (now - lastHeartbeat >= 120_000 &&
                        android.os.SystemClock.elapsedRealtime() >= nextHeartbeatAttempt) {
                    try {
                        sendHeartbeat(snapshot, RelayEgressGate.shared.generation());
                        nextHeartbeatAttempt = 0;
                        registrationRecovery.onAuthenticated();
                    } catch (Exception heartbeatError) {
                        // Do not spin the whole agent loop on a failed heartbeat.
                        nextHeartbeatAttempt = android.os.SystemClock.elapsedRealtime()
                                + RelayHTTPException.heartbeatRetryDelay(heartbeatError);
                        registrationRecovery.onFailure(heartbeatError, android.os.SystemClock.elapsedRealtime());
                        BridgeLog.error("standalone_heartbeat_failed", heartbeatError);
                    }
                }
                flushCallEvents();
                if (commandConfiguration.isCurrent(snapshot) && CommandPollingPolicy.shouldPoll(commandChannelConnected, lastCommandPoll, now,
                        commandRetry.remainingMillis(android.os.SystemClock.elapsedRealtime()))) {
                    lastCommandPoll = now;
                    try { pollCommands(snapshot); }
                    catch (Exception error) { if (commandConfiguration.isCurrent(snapshot)) commandFailure(snapshot.epoch(), -1, error); }
                }
                failures = 0;
                update("内置 Agent 在线 · Relay 已连接");
                Thread.sleep(2_000);
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
                return;
            } catch (Exception error) {
                failures++;
                registrationRecovery.onFailure(error, android.os.SystemClock.elapsedRealtime());
                store.recordError(error.getClass().getSimpleName() + ": " + error.getMessage());
                BridgeLog.error("standalone_agent_cycle_failed failures=" + failures, error);
                update("内置 Agent 正在重连 · " + failures);
                try { Thread.sleep(RelayRetryPolicy.delayMillis(failures, error)); }
                catch (InterruptedException interrupted) { Thread.currentThread().interrupt(); return; }
            }
        }
    }

    private void syncRegistration(JSONObject registration) throws Exception {
        if (HostProfile.PERSONAL) return; // Only Duo owns Apple token registration.
        JSONObject payload = RelayRegistrationPayload.forRelay(registration);
        int hash = RelayRegistrationPayload.syncKey(registration).hashCode();
        // A Relay 401 means the device record is gone; re-post the unchanged registration. The
        // signal is one-shot, so a failed re-post waits for the next back-off window instead of
        // retrying every cycle.
        if (registrationRecovery.takeResync(android.os.SystemClock.elapsedRealtime())) {
            BridgeLog.info("standalone_relay_reregister reason=unauthorized");
        } else if (hash == syncedRegistrationHash) {
            return;
        }
        relay.postJSON(registration, "/v1/devices/register", payload, 15_000);
        syncedRegistrationHash = hash;
        store.recordSuccess();
        BridgeLog.info("standalone_relay_registration_synced");
    }

    private void sendHeartbeat(RelayCommandConfiguration.Snapshot<JSONObject> snapshot,
                               RelayEgressGate.Generation generation) throws Exception {
        JSONObject registration = snapshot.registration();
        JSONObject heartbeat = identity(registration)
                .put("battery", AndroidBatteryStatus.snapshot(this))
                .put("event", "agent_heartbeat").put("agent_version", "standalone-0.1.0")
                .put("agent_id", registration.optString("android_agent_id", AndroidAgentIdentity.agentID(this)))
                .put("agent_kind", "standalone")
                .put("command_routing_version", 1)
                .put("device_name", AndroidAgentIdentity.deviceName())
                .put("manufacturer", registration.optString("android_manufacturer", android.os.Build.MANUFACTURER))
                .put("model", registration.optString("android_model", android.os.Build.MODEL))
                .put("phone_number", AndroidAgentIdentity.phoneNumber(this))
                .put("sim_slots", SimSlotJson.slots(this))
                .put("at_ok", true).put("cellular_state", "registered")
                .put("cellular_registration", "Android Telecom")
                .put("cellular_recovery", "not_required").put("ecm_carrier", "android-default");
        if (HostProfile.PERSONAL) HostProfile.smsRoster(this, registration, heartbeat);
        if (HostProfile.PERSONAL) relay.postJSON(registration, "/v2/events/update",
                PrivateCloud.update(this, registration, heartbeat), 12_000, generation);
        else relay.postJSON(registration, "/v1/events/heartbeat", heartbeat, 12_000, generation);
        lastHeartbeat = System.currentTimeMillis();
        if (HostProfile.PERSONAL)
            this.heartbeat = new Evidence(snapshot.epoch(), android.os.SystemClock.elapsedRealtime());
        store.recordHeartbeat();
    }

    private void pollCommands(RelayCommandConfiguration.Snapshot<JSONObject> snapshot) throws Exception {
        var generation = RelayEgressGate.shared.generation();
        if (!generation.isCurrent()) return;
        if (!commandConfiguration.isCurrent(snapshot)) return;
        JSONObject registration = snapshot.registration();
        String route = HostProfile.PERSONAL ? PrivateCloud.route(this,registration) : agentID(registration);
        JSONObject batch = relay.postJSON(registration, "/v2/commands/pull",
                HostProfile.PERSONAL ? new JSONObject().put("route",route) : identity(registration), 12_000, generation);
        JSONArray commands = batch.optJSONArray("commands");
        if (commands == null) return;
        if (HostProfile.PERSONAL)
            poll = new Evidence(snapshot.epoch(), android.os.SystemClock.elapsedRealtime());
        for (int index = 0; index < commands.length(); index++) {
            if (!generation.isCurrent()) return;
            if (!commandConfiguration.isCurrent(snapshot)) return;
            JSONObject command = commands.getJSONObject(index);
            if (!route.equals(command.optString("target_agent_id"))) continue;
            if (HostProfile.PERSONAL) {
                JSONObject receipt = receiveSealed(registration,command,
                        () -> generation.isCurrent() && commandConfiguration.isCurrent(snapshot));
                if (receipt != null) relay.postJSON(registration, "/v2/commands/complete",
                        receipt.put("route", route), 12_000, generation);
                continue;
            }
            String commandID = command.optString("command_id", "").toLowerCase();
            if (commandID.isBlank() || completedCommands.contains(commandID)) continue;
            JSONObject result;
            try {
                String expires = command.optString("expires_at", "");
                if (expires.isEmpty() || Instant.now().isAfter(Instant.parse(expires))) {
                    result = new JSONObject().put("command_id", commandID).put("status", "failed")
                            .put("error", "云端命令已过期");
                } else {
                    if (!commandConfiguration.isCurrent(snapshot)) return;
                    result = StandaloneAgentGateway.get(this).executeCloudCommand(command,
                            () -> generation.isCurrent() && commandConfiguration.isCurrent(snapshot));
                }
            } catch (Exception error) {
                result = new JSONObject().put("command_id", commandID).put("status", "failed")
                        .put("error", HostProfile.PERSONAL ? "command_failed" : DebugRedactor.sanitize(error.getMessage()));
            }
            JSONObject completion = identity(registration);
            for (String key : new String[]{"command_id", "status", "result", "error"}) {
                if (result.has(key)) completion.put(key, result.get(key));
            }
            if (!commandConfiguration.isCurrent(snapshot)) return;
            if (!generation.isCurrent()) return;
            relay.postJSON(registration, "/v2/commands/complete", completion, 12_000);
            rememberCompleted(commandID);
        }
    }

    private JSONObject receiveSealed(JSONObject registration, JSONObject command,
                                     java.util.function.BooleanSupplier live) {
        try { return PrivateCloud.execute(this, registration, command, live); }
        catch (Exception invalid) { return null; } // No untrusted echo, plaintext error or fallback.
    }

    private void commandLoop() {
        while (running) {
            var generation = RelayEgressGate.shared.generation();
            StandaloneWebSocket socket = null;
            long connectedAt = -1;
            long epoch = -1;
            RelayCommandConfiguration.Snapshot<JSONObject> snapshot = null;
            try {
                snapshot = commandConfiguration.snapshot();
                JSONObject registration = snapshot.registration();
                epoch = snapshot.epoch();
                if (registration == null || !store.cloudEnabled()) {
                    Thread.sleep(2_000);
                    continue;
                }
                if (!commandRetry.isCurrent(epoch)) { Thread.sleep(2_000); continue; }
                long cooldown = commandRetry.remainingMillis(android.os.SystemClock.elapsedRealtime());
                if (cooldown > 0) { Thread.sleep(Math.min(2_000, cooldown)); continue; }
                URI relayURI = URI.create(registration.getString("relay_url"));
                String deviceID = URLEncoder.encode(registration.getString("device_id"), "UTF-8")
                        .replace("+", "%20");
                URI endpoint = URI.create("wss://" + relayURI.getRawAuthority()
                        + "/v2/devices/" + deviceID + "/commands/connect?agent_id="
                        + URLEncoder.encode(agentID(registration), "UTF-8").replace("+", "%20"));
                String credential = registration.getString("device_secret");
                if (HostProfile.PERSONAL) {
                    String path = "/v2/commands/connect?route=" + PrivateCloud.route(this, registration);
                    endpoint = URI.create("wss://" + relayURI.getRawAuthority() + path);
                    credential = new RelayProof(credential,"GET",path,"").token();
                }
                final long connectionEpoch = epoch;
                socket = StandaloneWebSocket.connect(endpoint, credential,
                        attempt -> commandRetry.attach(connectionEpoch, attempt),
                        () -> (javax.net.ssl.SSLSocket)javax.net.ssl.SSLSocketFactory.getDefault().createSocket());
                if (!running || !commandRetry.attach(epoch, socket)) continue;
                commandSocket = socket;
                if (HostProfile.PERSONAL) socketEpoch = epoch;
                commandChannelConnected = true;
                connectedAt = android.os.SystemClock.elapsedRealtime();
                socket.setReadTimeout(20_000);
                BridgeLog.info("standalone_command_channel_connected");
                final var commandSnapshot = snapshot;
                while (running && generation.isCurrent() && commandConfiguration.isCurrent(snapshot)) {
                    try {
                        StandaloneWebSocket.Message message = socket.read();
                        if (message.opcode() != 1) continue;
                        JSONObject command = new JSONObject(new String(message.payload(), StandardCharsets.UTF_8));
                        if (!commandConfiguration.isCurrent(snapshot)) break;
                        if (!generation.isCurrent()) break;
                        if (HostProfile.PERSONAL) {
                            JSONObject receipt = receiveSealed(registration,command,
                                    () -> generation.isCurrent() && commandConfiguration.isCurrent(commandSnapshot));
                            if (receipt != null) socket.writeText(receipt.toString());
                            continue;
                        }
                        if (!agentID(registration).equals(command.optString("target_agent_id"))) continue;
                        JSONObject result = StandaloneAgentGateway.get(this).executeCloudCommand(command,
                                () -> generation.isCurrent() && commandConfiguration.isCurrent(commandSnapshot));
                        socket.writeText(result.toString());
                    } catch (SocketTimeoutException timeout) {
                        socket.writePing("command-keepalive".getBytes(StandardCharsets.US_ASCII));
                    }
                }
            } catch (InterruptedException interrupted) {
                Thread.currentThread().interrupt();
                return;
            } catch (Exception error) {
                if (running && commandConfiguration.isCurrent(snapshot)) commandFailure(epoch, connectedAt, error);
            } finally {
                commandChannelConnected = false;
                commandSocket = null;
                if (socket != null) socket.close();
            }
        }
    }

    private String commandScope(JSONObject registration) {
        String scope = null;
        if (!RelayEgressGate.shared.isBlocked() && running && registration != null && !registration.optBoolean("local_mode",false)
                && registration.optBoolean("cloud_enabled",true)) {
            String id = agentID(registration);
            if (RelayCommandRetryState.validAgentID(id)) {
                if (HostProfile.PERSONAL) {
                    try { return new JSONArray().put(registration.getString("relay_url"))
                            .put(registration.getString("device_secret")).put(PrivateCloud.route(this,registration)).toString(); }
                    catch (Exception unavailable) { return null; }
                }
                // Only transport identity participates: SIM, metadata and push-token refreshes do not reconnect.
                scope = new JSONArray().put(registration.optString("relay_url"))
                        .put(registration.optString("device_id")).put(registration.optString("device_secret"))
                        .put(id).toString();
            }
        }
        return scope;
    }

    private static String agentID(JSONObject registration) { return registration.optString("android_agent_id", ""); }

    private void commandFailure(long epoch, long connectedAt, Throwable error) {
        long now = android.os.SystemClock.elapsedRealtime();
        registrationRecovery.onFailure(error, now);
        RetryDecision decision = commandRetry.failedFor(epoch, now, connectedAt < 0 ? 0 : Math.max(0, now - connectedAt),
                error, java.util.concurrent.ThreadLocalRandom.current().nextDouble());
        if (decision == null) return;
        BridgeLog.info("standalone_command_retry reason=" + decision.reason() + " tier=" + decision.failures()
                + " delay_ms=" + decision.delayMillis() + " fallback=false");
    }

    private void flushCallEvents() {
        var generation = RelayEgressGate.shared.generation();
        if (store == null || !store.cloudEnabled()) return;
        JSONObject registration = store.registration();
        if (registration == null) return;
        synchronized (callEventLock) {
            for (int attempt = 0; attempt < 3; attempt++) {
                if (!generation.isCurrent()) return;
                String encoded = CALL_EVENTS.peek();
                if (encoded == null) return;
                try {
                    JSONObject event = new JSONObject(encoded);
                    if (HostProfile.PERSONAL) {
                        String route = event.getString("_route");
                        if (!PrivateCloud.route(this,registration).equals(route)) {
                            CALL_EVENTS.poll();
                            continue;
                        }
                        registration.put("_expected_route",route);
                    }
                    StandaloneCloudMediaManager.get(this).handleCallEvent(registration,event,relay);
                    if (!generation.isCurrent()) return;
                    CALL_EVENTS.poll();
                } catch (Exception error) {
                    if (!generation.isCurrent()) return;
                    if (callEventRetry.shouldDrop(encoded, error, android.os.SystemClock.elapsedRealtime())) {
                        // A refused or long-failing event must not hold every later event,
                        // including the "ended" that closes the cloud call, behind it.
                        CALL_EVENTS.poll();
                        BridgeLog.info("standalone_call_event_dropped " + CloudCallRetryPolicy.describe(error));
                        try {
                            StandaloneCloudMediaManager.get(this).abandonCallEvent(encoded);
                        } catch (RuntimeException abandonError) {
                            // The event is already out of the queue; escaping here would end the
                            // single event-worker thread and crash the process.
                            BridgeLog.error("standalone_call_event_drop_failed", abandonError);
                        }
                        continue;
                    }
                    BridgeLog.info("standalone_call_event_retry failures=" + (attempt + 1)
                            + " " + CloudCallRetryPolicy.describe(error));
                    try { Thread.sleep(500); } catch (InterruptedException interrupted) {
                        Thread.currentThread().interrupt();
                        return;
                    }
                    if (attempt == 2) return;
                }
            }
        }
    }

    private synchronized SMSSnapshot smsSnapshot() {
        var generation = RelayEgressGate.shared.generation();
        var snapshot = commandConfiguration.snapshot();
        long epoch = smsTransport.configure(snapshot.scope() == null ? null : Long.toString(snapshot.epoch()));
        return new SMSSnapshot(snapshot, epoch, generation);
    }

    private void smsLoop() {
        while (running) {
            try {
                var snapshot = smsSnapshot();
                if (snapshot.generation().isCurrent() && snapshot.configuration().scope() != null) flushEvents(snapshot);
            } catch (Exception error) {
                BridgeLog.error("standalone_sms_cycle_failed", error);
            }
            try { Thread.sleep(2_000); }
            catch (InterruptedException stopped) { Thread.currentThread().interrupt(); return; }
        }
    }

    private void flushEvents(SMSSnapshot snapshot) throws Exception {
        JSONObject registration = snapshot.configuration().registration();
        var generation = snapshot.generation();
        StandaloneSMSStore smsStore = new StandaloneSMSStore(this);
        Map<String, JSONObject> events = new LinkedHashMap<>();
        // With an E2E key for this registration every SMS goes up sealed (issue #24), never in plaintext.
        byte[] e2eKey = E2EKeyStore.forRegistration(this, registration);
        // Missing keys leave the ledger pending. Never build a plaintext payload in Personal.
        if (HostProfile.PERSONAL && e2eKey == null) return;
        String target = HostProfile.PERSONAL ? PrivateCloud.queueTarget(this,registration,e2eKey) : null;
        JSONArray smsPending = smsStore.cloudPending(target);
        E2ESMSCrypto.Keys keys = e2eKey == null ? null : E2ESMSCrypto.keys(e2eKey);
        for (int index = 0; index < smsPending.length(); index++) {
            if (!generation.isCurrent()) return;
            JSONObject source = smsPending.getJSONObject(index);
            String timestamp = CloudSMSUploader.uploadTimestamp(source.optString("timestamp", ""), System.currentTimeMillis());
            JSONObject sms = CloudSMSEvent.body(identity(registration), source, timestamp, keys, HostProfile.PERSONAL);
            events.put(source.getString("delivery_id"), HostProfile.PERSONAL
                    ? PrivateCloud.inbox(registration, e2eKey, sms) : sms);
        }
        long epoch = snapshot.configuration().epoch();
        if (HostProfile.PERSONAL && (smsDelivery == null || !smsDelivery.current(epoch)))
            smsDelivery = new CloudSMSDelivery(epoch, generation);
        CloudSMSDelivery delivery = smsDelivery;
        java.util.function.BooleanSupplier eligible = () -> running && generation.isCurrent()
                && commandConfiguration.isCurrent(snapshot.configuration()) && smsTransport.isCurrent(snapshot.epoch())
                && (!HostProfile.PERSONAL || target.equals(PrivateCloud.queueTarget(this)));
        CloudSMSDelivery.Request request = id -> {
            if (!eligible.getAsBoolean()) throw new java.io.IOException("stale_sms_operation");
            return relay.post(registration, HostProfile.PERSONAL ? "/v2/events/update" : "/v1/events/sms",
                    events.get(id), 12_000, generation, smsTransport, snapshot.epoch());
        };
        CloudSMSUploader.Sender sender = delivery == null
                ? id -> request.post(id).json() : delivery.observe(events.keySet(), request);
        // One SMS the Relay refuses or cannot push must neither stall the others nor fail the agent cycle.
        smsUploader.flush(new ArrayList<>(events.keySet()), sender,
                new CloudSMSUploader.Ledger() {
                    public void settled(String id) throws Exception {
                        if (eligible.getAsBoolean()) {
                            smsStore.markCloudSent(id);
                            if (delivery != null) BridgeLog.info("standalone_sms_upload_confirmed receipt=" + delivery.receipt());
                        }
                    }
                    public void rejected(String id) throws Exception {
                        if (eligible.getAsBoolean())
                            smsStore.markCloudRejected(id);
                    }
                }, this::smsFailure, android.os.SystemClock::elapsedRealtime,
                eligible, keys != null);
    }

    private void smsFailure(Throwable smsError, CloudSMSUploader.Verdict verdict, int attempt, long pauseMillis) {
        registrationRecovery.onFailure(smsError, android.os.SystemClock.elapsedRealtime());
        if (verdict == CloudSMSUploader.Verdict.DROP) {
            BridgeLog.info("standalone_sms_upload_dropped attempt=" + attempt + " " + CloudCallRetryPolicy.describe(smsError));
        } else {
            BridgeLog.info("standalone_sms_upload_retry verdict=" + verdict.name().toLowerCase(java.util.Locale.ROOT)
                    + " attempt=" + attempt + " pause_ms=" + pauseMillis + " " + CloudCallRetryPolicy.describe(smsError));
        }
    }

    private static JSONObject identity(JSONObject registration) throws Exception {
        return new JSONObject().put("device_id", registration.getString("device_id"))
                .put("agent_id", agentID(registration))
                .put("device_secret", registration.getString("device_secret"));
    }

    private void rememberCompleted(String commandID) {
        completedCommands.add(commandID);
        while (completedCommands.size() > 128) {
            completedCommands.remove(completedCommands.iterator().next());
        }
    }

    private void update(String detail) {
        if (HostProfile.PERSONAL) {
            Link link = link();
            detail = !store.configured() ? "等待配对" : !store.cloudEnabled() ? "云端已关闭"
                    : link.heartbeat && link.commands ? "云端已连接" : "正在连接云端";
        }
        long now = System.currentTimeMillis();
        if (!notificationGate.shouldPublish(detail, now)) return;
        getSystemService(android.app.NotificationManager.class).notify(
                BridgeNotification.WATCHDOG_ID, BridgeNotification.status(this, detail));
        notificationGate.published(detail, now);
    }

    @Override public void onDestroy() {
        running = false;
        if (instance == this) instance = null;
        START_GATE.destroyed(this);
        eventWorker.shutdownNow();
        if (commandConfiguration == null) { worker.shutdownNow(); super.onDestroy(); return; }
        HostPreferences.open(this, "standalone_agent").unregisterOnSharedPreferenceChangeListener(commandPreferences);
        commandConfiguration.stop();
        smsTransport.configure(null);
        StandaloneWebSocket socket = commandSocket;
        if (socket != null) socket.close();
        worker.shutdownNow();
        SIMSlotObserver.stop(this);
        SimSlotJson.stopSignals();
        StandaloneCloudMediaManager.get(this).close();
        BridgeLog.info("standalone_agent_destroyed");
        super.onDestroy();
    }
}
