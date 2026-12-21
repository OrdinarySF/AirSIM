package com.airsim.phonecontrol;

import org.json.JSONObject;

import java.io.Closeable;
import java.io.DataInputStream;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.security.SecureRandom;
import java.time.Instant;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/** Owns the single cloud call and bridges Relay WebSocket media to loopback Shizuku PCM. */
final class StandaloneCloudMediaManager implements Closeable {
    private static volatile StandaloneCloudMediaManager instance;

    static StandaloneCloudMediaManager get(android.content.Context context) {
        StandaloneCloudMediaManager value = instance;
        if (value == null) {
            synchronized (StandaloneCloudMediaManager.class) {
                value = instance;
                if (value == null) instance = value = new StandaloneCloudMediaManager(context);
            }
        }
        return value;
    }

    private final android.content.Context context;
    private final ExecutorService sessions = Executors.newCachedThreadPool();
    // Let bridge and Telecom waits share the worker pool without blocking the WSS reader.
    private final java.util.concurrent.Executor answers = sessions;
    private final Object lock = new Object();
    private CloudSession active;
    private final CloudCallRetryPolicy.IncomingIdentities<Descriptor> incomingIdentities =
            new CloudCallRetryPolicy.IncomingIdentities<>();

    private static String incomingKey(JSONObject registration, String androidID) {
        return registration.optString("relay_url") + "\n" + registration.optString("device_id") + "\n" + androidID;
    }

    private StandaloneCloudMediaManager(android.content.Context context) {
        this.context = context.getApplicationContext();
    }

    void startOutgoing(JSONObject call, CallRepository.OutgoingCallObservation observation) {
        var generation = RelayEgressGate.shared.generation();
        boolean started = false;
        try {
            if (call == null || !generation.isCurrent()) return;
            Descriptor descriptor = Descriptor.from(call);
            descriptor.outgoingObservation = observation;
            bindOutgoing(descriptor);
            start(descriptor, generation);
            started = true;
        }
        catch (Exception error) { BridgeLog.error("standalone_outgoing_media_invalid", error); }
        finally { if (!started && observation != null) observation.close(); }
    }

    private void bindOutgoing(Descriptor descriptor) {
        synchronized (descriptor) {
            if (!descriptor.androidID.isEmpty() || !"outgoing".equals(descriptor.direction)
                    || descriptor.outgoingObservation == null) return;
            // Creation is observed before dialing and survives Telecom removal. A delayed
            // terminal event can still clean up its own call, never an arbitrary old event.
            String candidate = descriptor.outgoingObservation.matchingCallID();
            if (!candidate.isEmpty()) {
                descriptor.androidID = candidate;
                descriptor.outgoingObservation.close();
                descriptor.outgoingObservation = null;
            }
        }
    }

    String androidCallIDFor(JSONObject call) {
        if (call == null) return "";
        synchronized (lock) {
            // Publish identity before waiting for HTTP: APNs can arrive even if its
            // HTTP acknowledgement is lost, and LAN answer must resolve that UUID.
            java.util.List<Descriptor> candidates = incomingIdentities.values();
            if (active != null) candidates.add(active.descriptor);
            for (Descriptor descriptor : candidates) {
                bindOutgoing(descriptor);
                String resolved = new CloudCallTarget(descriptor.callID, descriptor.callUUID,
                        descriptor.generation, descriptor.androidID).resolve(
                        call.optString("call_id"), call.optString("call_uuid"), call.optLong("generation", 1));
                if (!resolved.isEmpty() && CallRepository.state(resolved) >= 0) return resolved;
            }
            return "";
        }
    }

    record AnswerTarget(String androidID, boolean outgoing, int state, boolean waitingForTelecom) {}

    /** Resolve direction from our owned descriptor, never from an untrusted control frame. */
    AnswerTarget cloudAnswerTarget(JSONObject call) {
        if (call == null) return null;
        synchronized (lock) {
            var candidates = incomingIdentities.values();
            if (active != null && active.running && active.relayGeneration.isCurrent()) candidates.add(active.descriptor);
            for (Descriptor descriptor : candidates) {
                if (!descriptor.callID.equals(call.optString("call_id"))
                        || !descriptor.callUUID.equalsIgnoreCase(call.optString("call_uuid"))
                        || descriptor.generation != call.optLong("generation", -1)) continue;
                bindOutgoing(descriptor);
                boolean outgoing = "outgoing".equals(descriptor.direction);
                return new AnswerTarget(descriptor.androidID, outgoing, CallRepository.state(descriptor.androidID),
                        outgoing && descriptor.androidID.isEmpty() && descriptor.outgoingObservation != null);
            }
            return null;
        }
    }

    void handleCallEvent(JSONObject registration, JSONObject event, StandaloneRelayClient relay) throws Exception {
        var generation = RelayEgressGate.shared.generation();
        if (!generation.isCurrent()) return;
        String state = event.optString("state", "");
        String direction = event.optString("direction", "");
        String androidID = event.optString("call_id", "");
        Descriptor descriptor;
        synchronized (lock) {
            descriptor = active == null ? null : active.descriptor;
        }
        if ("incoming".equals(direction) && "incoming".equals(state) && descriptor == null) {
            // A queued ringing event can survive a Relay time-out until after the
            // carrier call has ended. Never wake CallKit with a stale ring.
            if (CallRepository.state(androidID) != android.telecom.Call.STATE_RINGING) {
                BridgeLog.info("standalone_incoming_skipped_ended");
                return;
            }
            String identityKey = incomingKey(registration, androidID);
            boolean retry = incomingIdentities.get(identityKey) != null;
            descriptor = incomingIdentities.getOrCreate(identityKey, () -> Descriptor.incoming(registration, androidID));
            BridgeLog.info("standalone_incoming_identity call_id=" + DebugRedactor.safeIdentifier(androidID)
                    + " call_uuid=" + DebugRedactor.safeIdentifier(descriptor.callUUID) + " retry=" + retry);
            JSONObject payload = identity(registration).put("event", "incoming_call")
                    .put("call_id", descriptor.callID).put("call_uuid", descriptor.callUUID)
                    .put("generation", descriptor.generation).put("call_secret", descriptor.secret)
                    .put("number", event.optString("number", "")).put("caller_name", "")
                    .put("slot_index", event.optInt("slot_index", -1))
                    .put("issued_at", Instant.now().toString())
                    .put("expires_at", Instant.now().plusSeconds(90).toString())
                    // Relay routing metadata only. There is no legacy wire codec in this Agent.
                    .put("media_transport", "legacy_pcm");
            // Keep ringing latency bounded; a failed call event stays queued for
            // the priority retry path instead of blocking the agent loop for 15s.
            postRelay(registration, relay, "/v2/events/call", payload, 5_000);
            // A call can end while HTTP is outstanding; never start its media afterward.
            if (CallRepository.state(androidID) == android.telecom.Call.STATE_RINGING) start(descriptor, generation);
        } else if (descriptor != null && descriptor.androidID.isEmpty()) {
            bindOutgoing(descriptor);
            synchronized (lock) {
                if (active != null && active.descriptor == descriptor) {
                    synchronized (active) {
                        if (active.running && active.mediaStarted && active.pcm != null && !active.pcm.isClosed()) {
                            if (!descriptor.androidID.isBlank()) {
                                RemoteAudioSessionRegistry.setCloud(active.pcm, true, descriptor.androidID);
                            }
                        }
                    }
                }
            }
        }
        if (descriptor == null) descriptor = incomingIdentities.get(incomingKey(registration, androidID));
        if (descriptor != null && !CloudCallTarget.owns(descriptor.androidID, androidID)) {
            // Call waiting, or a late event of an earlier call: it must not rewrite or end
            // the lifecycle of the call this session owns.
            BridgeLog.info("standalone_call_event_other_call state=" + state);
            return;
        }
        if (descriptor != null) {
            String phase = phase(state);
            if (!phase.isEmpty()) {
                // Carrier state must not wait behind slow HTTP or the PCM handshake.
                // Recheck the live owned Telecom call; a queued event alone is not proof.
                if ("active".equals(phase)) {
                    CloudSession session;
                    synchronized (lock) { session = active; }
                    if (session != null && session.descriptor == descriptor)
                        session.publishCarrierActive(session.webSocket, false);
                }
                JSONObject lifecycle = identity(registration).put("event", "call_state")
                        .put("call_id", descriptor.callID).put("call_uuid", descriptor.callUUID)
                        .put("generation", descriptor.generation).put("phase", phase)
                        .put("source", "agent").put("timestamp", Instant.now().toString())
                        .put("trace_id", "standalone-" + descriptor.callUUID + "-" + phase);
                postCallState(registration, relay, lifecycle);
                if ("active".equals(phase) || "ended".equals(phase)) {
                    JSONObject owner = identity(registration).put("event", "call_owner")
                            .put("call_id", descriptor.callID).put("call_uuid", descriptor.callUUID)
                            .put("generation", descriptor.generation).put("owner", "android")
                            .put("phase", phase)
                            .put("direction", direction)
                            .put("number", event.optString("number", ""))
                            .put("slot_index", event.optInt("slot_index", -1))
                            .put("timestamp", Instant.now().toString());
                    // Only an explicit native terminal fact can authorize a missed alert.
                    if ("ended".equals(phase) && event.has("missed"))
                        owner.put("missed", event.optBoolean("missed", false));
                    // Best effort: an older Relay may not know owner=android yet, and
                    // this notification must never block the authoritative call path.
                    try {
                        if (HostProfile.PERSONAL) postRelay(registration,relay,"",owner,12_000);
                        else relay.postJSON(registration, "/v1/events/call-owner", owner, 12_000);
                    } catch (Exception error) {
                        BridgeLog.info("standalone_call_owner_push_failed type="
                                + error.getClass().getSimpleName());
                    }
                }
            }
            if ("ended".equals(state)) closeActive(descriptor);
        }
    }

    /**
     * A crash/uninstall can leave a ringing/active lifecycle in Relay forever. The
     * next real call is then rejected with 409 identity_mismatch and never reaches
     * PushKit. Close only the exact stale identity returned by Relay, then retry the
     * current lifecycle once.
     */
    private void postCallState(JSONObject registration, StandaloneRelayClient relay,
                               JSONObject lifecycle) throws Exception {
        postRelay(registration, relay, "/v2/events/call-state", lifecycle, 12_000);
    }

    private static long eventAgeMillis(JSONObject event) {
        String eventID = event.optString("event_id", "");
        int dash = eventID.indexOf('-');
        if (dash <= 0) return 0;
        try { return Math.max(0, System.currentTimeMillis() - Long.parseLong(eventID.substring(0, dash))); }
        catch (NumberFormatException ignored) { return 0; }
    }

    private void postRelay(JSONObject registration, StandaloneRelayClient relay, String path,
                           JSONObject payload, int timeoutMillis) throws Exception {
        if (HostProfile.PERSONAL) {
            relay.postJSON(registration,"/v2/events/update",PrivateCloud.update(context,registration,payload),timeoutMillis);
            return; // Never synthesize an ended event from an unauthenticated 409 body.
        }
        try {
            relay.postJSON(registration, path, payload, timeoutMillis);
        } catch (RelayHTTPException error) {
            if (error.statusCode() != 409) throw error;
            JSONObject response;
            try { response = new JSONObject(error.detailBody()); }
            catch (Exception ignored) { throw error; }
            if (!"identity_mismatch".equals(response.optString("reason"))) throw error;
            JSONObject stale = response.optJSONObject("lifecycle");
            if (stale == null || stale.optString("call_id").isBlank()
                    || stale.optString("call_uuid").isBlank()) throw error;
            JSONObject ended = identity(registration)
                    .put("event", "call_state")
                    .put("call_id", stale.optString("call_id"))
                    .put("call_uuid", stale.optString("call_uuid"))
                    .put("generation", Math.max(1, stale.optLong("generation", 1)))
                    .put("phase", "ended")
                    .put("source", "agent")
                    .put("timestamp", Instant.now().toString())
                    .put("trace_id", "standalone-stale-" + stale.optString("call_uuid"));
            relay.postJSON(registration, "/v2/events/call-state", ended, 12_000);
            BridgeLog.info("standalone_cloud_stale_call_cleared");
            relay.postJSON(registration, path, payload, timeoutMillis);
        }
    }

    private void start(Descriptor descriptor, RelayEgressGate.Generation generation) {
        synchronized (lock) {
            if (!generation.isCurrent()) return;
            if (active != null && active.descriptor.same(descriptor)) return;
            if (active != null) active.close();
            active = new CloudSession(descriptor, generation);
            sessions.execute(active);
        }
    }

    /**
     * The Relay will never take this queued call event. When it was the carrier's "ended", still
     * close the cloud call of that Android call, or its media session keeps reconnecting.
     */
    void abandonCallEvent(String encoded) {
        JSONObject event;
        try { event = new JSONObject(encoded); } catch (Exception ignored) { return; }
        if (!"ended".equals(event.optString("state", ""))) return;
        String androidID = event.optString("call_id", "");
        synchronized (lock) {
            if (active != null && CloudCallTarget.owns(active.descriptor.androidID, androidID)) {
                String callUUID = active.descriptor.callUUID;
                active.close();
                active = null;
                BridgeLog.info("standalone_cloud_call_closed_unconfirmed call_uuid="
                        + DebugRedactor.safeIdentifier(callUUID));
            }
        }
    }

    private void closeActive(Descriptor descriptor) {
        synchronized (lock) {
            if (active != null && active.descriptor.same(descriptor)) {
                active.close();
                active = null;
            }
        }
    }

    private final InetSocketAddress pcmEndpoint = new InetSocketAddress("127.0.0.1", 7580);
    private final java.util.function.LongSupplier pcmClock = System::nanoTime;

    private final class CloudSession implements Runnable, Closeable {
        final Descriptor descriptor;
        final CloudCallRetryPolicy.MediaRetry mediaRetry = new CloudCallRetryPolicy.MediaRetry();
        final RelayEgressGate.Generation relayGeneration;
        volatile boolean running = true;
        volatile StandaloneWebSocket webSocket;
        volatile Socket pcm;
        volatile CloudPCMMediaPump mediaPump;
        private Object pcmRecoveryOwner;
        private volatile VoiceSession voice;
        private VoiceSession pendingAnswer;
        private String peerID = "";
        private String helloNonce = "";
        private String client = "";
        private long sequence;
        private VoiceSession.Binding signalKey;
        private String challengeNonce = "";
        private final java.util.LinkedHashSet<String> retiredPeers = new java.util.LinkedHashSet<>();
        private final java.util.LinkedHashSet<String> retiredChallenges = new java.util.LinkedHashSet<>();
        private Socket openingPCM;
        private String answerIntent;
        volatile boolean mediaStarted;
        volatile boolean earlyMediaAccepted;
        private StandaloneWebSocket carrierActiveOwner;
        private volatile CloudPCMAudioQueue.Policy audioBufferPolicy = CloudPCMAudioQueue.Policy.automatic();
        private boolean audioBufferPolicyReceived;
        final long earlyMediaDeadline = System.nanoTime() + 120_000_000_000L;
        private volatile long pcmEpoch;

        CloudSession(Descriptor descriptor) { this(descriptor, RelayEgressGate.shared.generation()); }
        CloudSession(Descriptor descriptor, RelayEgressGate.Generation generation) {
            this.descriptor = descriptor;
            this.relayGeneration = generation;
        }

        @Override public void run() {
            int reconnectFailures = 0;
            while (running && relayGeneration.isCurrent()) {
                StandaloneWebSocket owner = null;
                boolean connected = false;
                // Recheck the registered origin before sending any credential, including on retry.
                URI endpoint;
                try {
                    String origin = VoiceKeyStore.mediaOrigin(context, descriptor.relayURL);
                    endpoint = URI.create(origin.replaceFirst("^https:", "wss:")
                            + "/v1/calls/" + descriptor.callUUID + "/connect?role=agent");
                } catch (Exception invalidOrigin) {
                    close();
                    return;
                }
                try {
                    String credential = descriptor.secret;
                    if (HostProfile.PERSONAL) {
                        JSONObject registration = new StandaloneAgentStore(context).registration();
                        String path = "/v2/calls/"+CloudBox.digest(descriptor.secret)+"/connect?role=agent";
                        endpoint = URI.create("wss://"+endpoint.getRawAuthority()+path);
                        credential = new RelayProof(registration.getString("device_secret"),"GET",path,"").token();
                        signalKey = PrivateCloud.trusted(context,registration);
                    }
                    owner = StandaloneWebSocket.connect(endpoint, credential);
                    synchronized (this) {
                        if (!running || !relayGeneration.isCurrent()) { closeSocket(owner); return; }
                        webSocket = owner;
                    }
                    mediaRetry.authenticated();
                    sendSignal(owner, status("agent_ready", ""));
                    BridgeLog.info("standalone_cloud_media_connected call_uuid="
                            + DebugRedactor.safeIdentifier(descriptor.callUUID));
                    connected = true;
                    reconnectFailures = 0;
                    readLoop(owner);
                } catch (Exception error) {
                    detach(owner);
                    if (running) {
                        connected = false;
                        reconnectFailures = Math.min(4, reconnectFailures + 1);
                        BridgeLog.error("standalone_cloud_media_disconnected", error);
                        var outcome = mediaRetry.outcome(error, CallRepository.state(descriptor.androidID),
                                android.os.SystemClock.elapsedRealtime());
                        if (outcome != CloudCallRetryPolicy.MediaOutcome.RECONNECT) {
                            // Relay no longer has this call (ended, expired or never stored),
                            // so every reconnect with this secret would be refused again.
                            BridgeLog.info("standalone_cloud_media_abandoned call_uuid="
                                    + DebugRedactor.safeIdentifier(descriptor.callUUID) + " " + CloudCallRetryPolicy.describe(error));
                            synchronized (lock) {
                                if (outcome == CloudCallRetryPolicy.MediaOutcome.STOP_AND_RELEASE && active == this) active = null;
                            }
                            close();
                        }
                    }
                } finally {
                    detach(owner);
                    closeSocket(owner);
                    synchronized (this) {
                        if (signalKey != null) signalKey.close();
                        signalKey = null;
                        client = "";
                    }
                }
                if (running) {
                    // A Relay/DO failure or quota exhaustion must not turn into a
                    // 1 Hz request loop. Back off to at most one attempt per 15 s.
                    long delay = connected ? 1_000L : Math.min(15_000L, 1_000L << reconnectFailures);
                    if (!connected) {
                        BridgeLog.info("standalone_cloud_media_retry delay_ms=" + delay
                                + " failures=" + reconnectFailures);
                    }
                    try { Thread.sleep(delay); }
                    catch (InterruptedException interrupted) { Thread.currentThread().interrupt(); return; }
                }
            }
        }

        private synchronized void detach(StandaloneWebSocket owner) {
            if (owner == null || webSocket != owner) return;
            webSocket = null;
            revokeVoice();
            peerID = "";
            retiredPeers.clear();
        }

        private void readLoop(StandaloneWebSocket owner) throws Exception {
            while (running && webSocket == owner) {
                StandaloneWebSocket.Message message = owner.read();
                if (!current(owner)) return;
                if (message.opcode() == 2) {
                    try {
                        VoiceSession channel = voice;
                        if (channel == null) throw new java.security.GeneralSecurityException();
                        byte[] pcmFrame = channel.open(message.payload());
                        CloudPCMMediaPump pump = mediaPump;
                        if (pump != null && running && webSocket == owner && relayGeneration.isCurrent()
                                && duplexEligible()) pump.receive(pcmFrame);
                    } catch (Exception invalid) {
                        voiceFailure(owner);
                        return;
                    }
                    continue;
                }
                JSONObject control = new JSONObject(new String(message.payload(), StandardCharsets.UTF_8));
                if (control.has("event")) {
                    peerEvent(owner, control);
                    continue;
                }
                if (HostProfile.PERSONAL) {
                    String connection = control.getString("connection_id");
                    control = new CloudBox(signalKey).open("control", descriptor.callUUID, control.getString("box"), 20);
                    control.put("connection_id",connection);
                }
                String action = control.optString("action", "");
                if (HostProfile.PERSONAL && !"voice_hello".equals(action) && !"answer".equals(action)) continue;
                if (!"voice_hello".equals(action) && !"answer".equals(action)
                        && !"reject".equals(action) && !"end".equals(action)) continue;
                // The socket token scopes a session; the frame must also name that
                // exact call. Never let a delayed control operate the replacement.
                if (!descriptor.callID.equals(control.optString("call_id"))
                        || !descriptor.callUUID.equalsIgnoreCase(control.optString("call_uuid"))
                        || descriptor.generation != control.optLong("generation", -1)) continue;
                if (!acceptPeer(owner, control, action)) continue;
                try {
                    if ("voice_hello".equals(action)) {
                        challenge(owner, control);
                        continue;
                    }
                    if ("answer".equals(action)) {
                        VoiceSession channel = voice;
                        if (channel == null) throw new java.security.GeneralSecurityException();
                        channel.verifyAnswer(control);
                    }
                } catch (Exception invalid) {
                    voiceFailure(owner);
                    return;
                }
                // Buffer hints cannot select a codec, disable authentication or retune a live call.
                if ("answer".equals(action) && !audioBufferPolicyReceived) {
                    earlyMediaAccepted = control.optInt("early_media_version", 0) == 1;
                    audioBufferPolicy = CloudPCMAudioQueue.Policy.fromWire(
                            control.optInt("audio_buffer_version", 0),
                            control.optString("audio_buffer_mode", "automatic"),
                            control.optInt("audio_buffer_ms", 0));
                    audioBufferPolicyReceived = true;
                    BridgeLog.info("cloud_audio_buffer target_ms=" + audioBufferPolicy.minimum * 20
                            + " max_ms=" + audioBufferPolicy.maximum * 20);
                }
                // The Relay can rewrite command_id. A replay or reconnect must not
                // turn an uncertain Telecom answer into a second side effect.
                String commandID = control.optString("command_id", UUID.randomUUID().toString());
                if ("answer".equals(action)) {
                    if (answerIntent == null) answerIntent = commandID;
                    commandID = answerIntent;
                }
                JSONObject command = new JSONObject().put("command_id", commandID)
                        .put("type", "call_control").put("action", action)
                        .put("call", new JSONObject().put("call_id", descriptor.callID)
                                .put("call_uuid", descriptor.callUUID)
                                .put("generation", descriptor.generation));
                if ("answer".equals(action)) {
                    // Keep reading peer events while the bridge probe and Telecom wait.
                    VoiceSession channel = voice;
                    synchronized (this) {
                        if (channel == null || !authorized(owner, channel) || pendingAnswer == channel) continue;
                        pendingAnswer = channel;
                    }
                    answers.execute(() -> answer(owner, channel, command));
                } else {
                    synchronized (this) { revokeVoice(); }
                    JSONObject result = StandaloneAgentGateway.get(context).executeMediaCommand(command,
                            () -> current(owner));
                    if (!current(owner)) return;
                    if (!"completed".equals(result.optString("status"))) {
                        sendSignal(owner, status("action_error", result.optString("error", "Telecom command failed")));
                        continue;
                    }
                    sendSignal(owner, status("reject".equals(action) ? "rejected" : "ended", ""));
                    running = false;
                }
            }
        }

        private boolean current(StandaloneWebSocket owner) {
            return running && webSocket == owner && relayGeneration.isCurrent();
        }

        private boolean authorized(StandaloneWebSocket owner, VoiceSession channel) {
            return current(owner) && voice == channel;
        }

        private void answer(StandaloneWebSocket owner, VoiceSession channel, JSONObject command) {
            try {
                if (!authorized(owner, channel)) return;
                JSONObject result = StandaloneAgentGateway.get(context).executeMediaCommand(command,
                        () -> authorized(owner, channel));
                synchronized (this) {
                    if (!authorized(owner, channel)) return;
                    if (!"completed".equals(result.optString("status"))) {
                        String error = result.optString("error", "Telecom command failed");
                        boolean unavailable = "audio_bridge_unavailable".equals(error);
                        // A terminal refusal consumes this challenge even if the peer stays connected.
                        if (unavailable) revokeVoice();
                        sendSignal(owner, status(unavailable ? "answer_unavailable" : "action_error", error));
                        return;
                    }
                    int state = CallRepository.state(descriptor.androidID);
                    if (state < 0 || state == android.telecom.Call.STATE_DISCONNECTING
                            || state == android.telecom.Call.STATE_DISCONNECTED) return;
                    sendSignal(owner, channel.acknowledge().toString());
                    boolean startMedia = !mediaStarted;
                    mediaStarted = true;
                    publishCarrierActive(owner, true);
                    if (startMedia) {
                        long epoch = ++pcmEpoch;
                        sessions.execute(() -> runPCM(owner, epoch));
                    }
                }
            } catch (Exception failed) {
                synchronized (this) {
                    if (authorized(owner, channel)) {
                        BridgeLog.info("standalone_cloud_answer_failed type=" + failed.getClass().getSimpleName());
                        revokeVoice();
                        closeSocket(owner);
                    }
                }
            } finally {
                synchronized (this) {
                    if (pendingAnswer == channel) pendingAnswer = null;
                }
            }
        }

        private void retire(java.util.LinkedHashSet<String> entries, String value) {
            if (value.isEmpty()) return;
            entries.add(value);
            if (entries.size() > 64) entries.remove(entries.iterator().next());
        }

        // Relay IDs route lifecycle events only. Every new peer still needs a
        // fresh ASV1 challenge, even when it repeats the same iPhone nonce.
        private synchronized void peerEvent(StandaloneWebSocket owner, JSONObject control) {
            if (!current(owner)) return;
            String event = control.optString("event");
            boolean connected = "peer_connected".equals(event);
            if (!connected && !"peer_disconnected".equals(event)) return;
            String role = control.optString("role");
            if ("watch".equals(role) || "agent".equals(role)) return;
            String id = "iphone".equals(role) ? control.optString("connection_id", "") : "";
            if (retiredPeers.contains(id)) return;
            if (!id.isEmpty() && !peerID.isEmpty()) {
                if (connected && id.equals(peerID)) return; // duplicate
                if (!connected && !id.equals(peerID)) return; // departed peer
            }
            retire(retiredPeers, peerID);
            if (!connected) retire(retiredPeers, id);
            peerID = connected ? id : "";
            revokeVoice();
        }

        private synchronized boolean acceptPeer(StandaloneWebSocket owner, JSONObject control, String action) {
            String id = control.optString("connection_id", "");
            if (!current(owner) || retiredPeers.contains(id)) return false;
            // Late proofs must not terminate a newly authenticated replacement,
            // even when the Relay has overwritten their connection ID.
            if ("answer".equals(action) && retiredChallenges.contains(control.optString("voice_a"))) return false;
            if (peerID.equals(id)) return true;
            if (peerID.isEmpty() && voice == null) {
                // An already-connected iPhone may have queued a hello before the Agent joined.
                peerID = id;
                return true;
            }
            // No matching connection boundary. Drop both the ambiguous input and old grant.
            retire(retiredPeers, peerID);
            peerID = "";
            revokeVoice();
            return false;
        }

        private void challenge(StandaloneWebSocket owner, JSONObject control) throws Exception {
            String nonce = control.optString("voice_i", "");
            synchronized (this) {
                if (!current(owner)) return;
                if (voice != null && !helloNonce.equals(nonce)) revokeVoice();
            }
            VoiceSession channel = voice;
            if (channel == null) {
                channel = new VoiceSession(VoiceKeyStore.trusted(context, descriptor.relayURL),
                        descriptor.callID, descriptor.callUUID, descriptor.generation, descriptor.direction,
                        new SecureRandom());
            }
            synchronized (this) {
                if (!current(owner)) {
                    channel.close();
                    return;
                }
                voice = channel;
                JSONObject response = channel.challenge(control);
                client = nonce;
                helloNonce = nonce;
                challengeNonce = response.getString("voice_a");
                sendSignal(owner, response.toString());
            }
        }

        private void revokeVoice() {
            VoiceSession previous = voice;
            voice = null;
            pendingAnswer = null;
            retire(retiredChallenges, challengeNonce);
            challengeNonce = helloNonce = "";
            if (previous != null) previous.close();
            earlyMediaAccepted = false;
            audioBufferPolicyReceived = false;
            stopMedia();
        }

        private void stopMedia() {
            ++pcmEpoch;
            mediaStarted = false;
            carrierActiveOwner = null;
            closeSocket(openingPCM);
            openingPCM = null;
            releasePCMRecovery();
            RemoteAudioSessionRegistry.setCloud(pcm, false, "");
            closeSocket(mediaPump);
            mediaPump = null;
            closeSocket(pcm);
            pcm = null;
        }

        private synchronized void voiceFailure(StandaloneWebSocket owner) throws Exception {
            if (!running || webSocket != owner) return;
            revokeVoice();
            BridgeLog.info("standalone_voice_authentication_failed");
            try { sendSignal(owner, status("voice_error", "云端音频验证失败，请更新两端、重新配对并核对通话指纹")); }
            finally { running = false; }
        }

        private boolean earlyEligible() {
            return earlyMediaAccepted && System.nanoTime() < earlyMediaDeadline && "outgoing".equals(descriptor.direction)
                    && AndroidEarlyMedia.supported(context)
                    && CallRepository.earlyMediaEligible(descriptor.androidID)
                    && CallRepository.state(descriptor.androidID) == android.telecom.Call.STATE_DIALING;
        }

        private boolean duplexEligible() {
            int state = CallRepository.state(descriptor.androidID);
            return state == android.telecom.Call.STATE_ACTIVE || state == android.telecom.Call.STATE_HOLDING;
        }

        private synchronized void publishCarrierActive(StandaloneWebSocket owner, boolean replay) {
            if (owner == null || !running || webSocket != owner || !mediaStarted
                    || !relayGeneration.isCurrent() || !duplexEligible()
                    || voice == null || !voice.ready() || (!replay && carrierActiveOwner == owner)) return;
            try {
                sendSignal(owner, voice.active().toString());
                carrierActiveOwner = owner;
                BridgeLog.info("standalone_cloud_carrier_active call_uuid="
                        + DebugRedactor.safeIdentifier(descriptor.callUUID) + " replay=" + replay);
            } catch (Exception error) {
                // The HTTP lifecycle path still runs. A new socket/answer retries the fact.
                BridgeLog.error("standalone_cloud_carrier_state_failed", error);
            }
        }

        /** Preserve this call's ownership while live signaling replaces established audio.
         * This does not mark PCM active and is bounded by runPCM's startup deadline. */
        private void beginPCMRecovery(StandaloneWebSocket owner) {
            if (pcmRecoveryOwner == null && running && webSocket == owner && relayGeneration.isCurrent()
                    && duplexEligible() && !descriptor.androidID.isEmpty()) {
                pcmRecoveryOwner = new Object();
                RemoteAudioSessionRegistry.ownCall(pcmRecoveryOwner, descriptor.androidID);
            }
        }

        private void releasePCMRecovery() {
            Object previous = pcmRecoveryOwner;
            pcmRecoveryOwner = null;
            if (previous != null) RemoteAudioSessionRegistry.releaseCall(previous);
        }

        private boolean pcmCurrent(StandaloneWebSocket owner, long epoch) {
            return current(owner) && mediaStarted && pcmEpoch == epoch;
        }

        private synchronized void earlyUnavailable(StandaloneWebSocket owner, long epoch, String reason) throws Exception {
            if (pcmCurrent(owner, epoch)) sendSignal(owner, status("early_media_unavailable", reason));
        }

        private void runPCM(StandaloneWebSocket owner, long epoch) {
            long startupDeadline = 0; // Retry budget begins when duplex is actually needed.
            Socket connection = null;
            Boolean receiveOnly = null;
            boolean earlyFailed = false;
            int pcmAttempt = 0;
            long lastDiagnostic = 0;
            try {
                while (pcmCurrent(owner, epoch)) {
                    bindOutgoing(descriptor);
                    boolean duplex = duplexEligible();
                    // Also recover if a Telecom event was dropped; do this before any
                    // potentially blocking audio connection/read operation.
                    synchronized (this) {
                        if (!pcmCurrent(owner, epoch)) return;
                        publishCarrierActive(owner, false);
                    }
                    boolean early = !duplex && !earlyFailed && earlyEligible();
                    // Revoke the old media before opening a new direction. This
                    // loop also observes Telecom independently of slow Relay POSTs.
                    if (connection != null && (receiveOnly ? !early : !duplex)) {
                        synchronized (this) {
                            if (pcm == connection) {
                                if (duplex) { beginPCMRecovery(owner); startupDeadline = 0; }
                                pcm = null;
                                RemoteAudioSessionRegistry.setCloud(connection, false, "");
                                closeSocket(mediaPump); mediaPump = null;
                            }
                        }
                        closeSocket(connection); connection = null;
                        if (Boolean.TRUE.equals(receiveOnly) && !duplex)
                            earlyUnavailable(owner, epoch, "运营商下行已停止");
                    }
                    if (connection == null && (duplex || early)) {
                        final boolean rxOnly = early;
                        if (!rxOnly && startupDeadline == 0) startupDeadline = pcmClock.getAsLong() + 45_000_000_000L;
                        final Socket next = LocalPCMSocket.create();
                        synchronized (this) {
                            if (!pcmCurrent(owner, epoch)) { closeSocket(next); return; }
                            openingPCM = next;
                        }
                        var diagnosticUp = new java.util.concurrent.atomic.AtomicLong();
                        var diagnosticDown = new java.util.concurrent.atomic.AtomicLong();
                        var telemetry = PCMRelayTelemetry.begin(descriptor.androidID, diagnosticUp, diagnosticDown, "云端");
                        String pcmPhase = "connect";
                        pcmAttempt++;
                        try {
                            next.connect(pcmEndpoint, 2_000);
                            next.setTcpNoDelay(true); next.setSoTimeout(5_000);
                            OutputStream output = next.getOutputStream();
                            if (!pcmCurrent(owner, epoch)) throw new java.io.IOException("stale PCM connection");
                            byte[] hello = rxOnly ? "AIRSIMRX01\n".getBytes(StandardCharsets.US_ASCII)
                                    : HandsfreeHello.duplex(next, descriptor.androidID);
                            if (!pcmCurrent(owner, epoch)) throw new java.io.IOException("stale PCM handshake");
                            output.write(hello);
                            output.flush();
                            pcmPhase = "handshake";
                            byte[] ready = new byte[11];
                            new DataInputStream(next.getInputStream()).readFully(ready);
                            if (!"AIRSIMREADY".equals(new String(ready, StandardCharsets.US_ASCII)))
                                throw new java.io.IOException("PCM handshake failed");
                            next.setSoTimeout(0);
                            pcmPhase = "stream_setup";
                            BridgeLog.info("standalone_pcm_ready attempt=" + pcmAttempt + " receive_only=" + rxOnly);
                            synchronized (this) {
                                VoiceSession channel = voice;
                                if (!pcmCurrent(owner, epoch) || openingPCM != next
                                        || channel == null || !channel.ready()
                                        || (rxOnly ? !earlyEligible() : !duplexEligible())) {
                                    PCMRelayTelemetry.end(telemetry);
                                    closeSocket(next); continue;
                                }
                                openingPCM = null;
                                pcm = next;
                                // Early-media capability still requires READY. Carrier ACTIVE
                                // is reported separately from the audio handshake above.
                                if (rxOnly) sendSignal(owner, status("early_media_ready_v1", ""));
                                else publishCarrierActive(owner, false);
                                boolean[] first = {true};
                                mediaPump = new CloudPCMMediaPump(next.getInputStream(), output, frame -> {
                                    if (pcm != next || !pcmCurrent(owner, epoch)
                                            || (rxOnly ? !earlyEligible() : !duplexEligible())) return;
                                    byte[] sealed;
                                    try { sealed = channel.seal(frame); }
                                    catch (java.security.GeneralSecurityException invalid) {
                                        synchronized (this) {
                                            if (pcm == next && pcmEpoch == epoch) {
                                                voiceFailure(owner);
                                                closeSocket(owner);
                                            }
                                        }
                                        return;
                                    }
                                    synchronized (owner) {
                                        if (pcm != next || !pcmCurrent(owner, epoch)) return;
                                        owner.writeBinary(sealed);
                                    }
                                    diagnosticDown.addAndGet(frame.length);
                                    if (first[0]) {
                                        first[0] = false;
                                        BridgeLog.info("standalone_pcm_first_frame receive_only=" + rxOnly);
                                        synchronized (owner) {
                                            if (pcm == next && pcmCurrent(owner, epoch))
                                                sendSignal(owner, status("pcm_first_frame", ""));
                                        }
                                    }
                                }, error -> {
                                    if (pcm == next && pcmCurrent(owner, epoch)) {
                                        BridgeLog.error("standalone_pcm_bridge_failed phase=stream", error);
                                        // Keep signaling alive even when optional early media fails.
                                        closeSocket(next);
                                    }
                                }, sessions, rxOnly, audioBufferPolicy);
                                mediaPump.observe(telemetry, null, diagnosticUp);
                                PCMRelayTelemetry.ready(telemetry);
                                mediaPump.start();
                                // Bind the replacement first: no moment without an owner,
                                // even if an older timeout is already queued on the main thread.
                                RemoteAudioSessionRegistry.setCloud(next, true, descriptor.androidID);
                                releasePCMRecovery();
                            }
                            connection = next; receiveOnly = rxOnly;
                        } catch (Exception error) {
                            PCMRelayTelemetry.failed(telemetry); PCMRelayTelemetry.end(telemetry);
                            closeSocket(next);
                            if (!pcmCurrent(owner, epoch)) return;
                            long now = pcmClock.getAsLong();
                            if (pcmAttempt == 1 || now - lastDiagnostic >= 5_000_000_000L || rxOnly
                                    || now > startupDeadline) {
                                lastDiagnostic = now;
                                BridgeLog.error("standalone_pcm_start_failed phase=" + pcmPhase
                                        + " attempt=" + pcmAttempt + " receive_only=" + rxOnly, error);
                            }
                            if (rxOnly) {
                                earlyFailed = true;
                                earlyUnavailable(owner, epoch, "此设备未提供可用的运营商下行音频");
                            } else if (pcmClock.getAsLong() > startupDeadline) throw error;
                        } finally {
                            synchronized (this) {
                                if (openingPCM == next) openingPCM = null;
                            }
                        }
                    }
                    if (connection != null && connection.isClosed()) {
                        if (Boolean.TRUE.equals(receiveOnly)) {
                            earlyFailed = true;
                            earlyUnavailable(owner, epoch, "运营商下行已停止");
                        }
                        synchronized (this) {
                            if (pcm == connection) {
                                if (duplex) { beginPCMRecovery(owner); startupDeadline = 0; }
                                pcm = null;
                                RemoteAudioSessionRegistry.setCloud(connection, false, "");
                                closeSocket(mediaPump); mediaPump = null;
                            }
                        }
                        connection = null;
                    }
                    Thread.sleep(connection == null && duplex ? 750 : 50);
                }
            } catch (Exception error) {
                if (running && webSocket == owner) BridgeLog.error("standalone_pcm_bridge_failed", error);
            } finally {
                synchronized (this) {
                    if (webSocket == owner && pcmEpoch == epoch) stopMedia();
                }
            }
        }

        private synchronized void sendSignal(StandaloneWebSocket owner, String text) throws Exception {
            if (!current(owner)) return;
            if (HostProfile.PERSONAL) {
                JSONObject data = new JSONObject(text).put("client",client).put("sequence",++sequence);
                String box = new CloudBox(signalKey).seal("signal",descriptor.callUUID,data);
                text = new JSONObject().put("box",box).toString();
            }
            owner.writeText(text);
        }

        private String status(String value, String message) throws Exception {
            JSONObject result = new JSONObject().put("status", value).put("call_id", descriptor.callID)
                    .put("call_uuid", descriptor.callUUID).put("generation", descriptor.generation);
            if (!message.isEmpty()) result.put("message", message);
            return result.toString();
        }

        @Override public synchronized void close() {
            running = false;
            revokeVoice();
            synchronized (descriptor) {
                if (descriptor.outgoingObservation != null) descriptor.outgoingObservation.close();
            }
            closeSocket(webSocket);
        }
    }

    private static final class Descriptor {
        final String callID;
        final String callUUID;
        final long generation;
        final String secret;
        final String relayURL;
        final String direction;
        CallRepository.OutgoingCallObservation outgoingObservation;
        volatile String androidID;

        Descriptor(String callID, String callUUID, long generation, String secret,
                   String relayURL, String direction, String androidID) {
            this.callID = callID;
            this.callUUID = callUUID;
            this.generation = generation <= 0 ? 1 : generation;
            this.secret = secret;
            this.relayURL = relayURL;
            this.direction = direction;
            this.androidID = androidID;
        }

        static Descriptor from(JSONObject call) {
            Descriptor result = new Descriptor(call.optString("call_id"), call.optString("call_uuid"),
                    call.optLong("generation", 1), call.optString("call_secret"),
                    call.optString("relay_url"), call.optString("direction", "outgoing"), "");
            result.validate();
            return result;
        }

        static Descriptor incoming(JSONObject registration, String androidID) {
            byte[] secret = new byte[32];
            new SecureRandom().nextBytes(secret);
            StringBuilder encoded = new StringBuilder(64);
            for (byte value : secret) encoded.append(String.format("%02x", value & 0xff));
            // Telecom assigns a UUID. Share it across LAN, iPhone and Watch pushes.
            // Keep compatibility with older/custom repositories using non-UUID IDs.
            String incomingUUID;
            try { incomingUUID = UUID.fromString(androidID).toString(); }
            catch (IllegalArgumentException invalid) { incomingUUID = UUID.randomUUID().toString(); }
            Descriptor result = new Descriptor(androidID, incomingUUID, 1,
                    encoded.toString(), registration.optString("relay_url"), "incoming", androidID);
            result.validate();
            return result;
        }

        private void validate() {
            if (callID.isBlank() || !UUID.fromString(callUUID).toString().equalsIgnoreCase(callUUID)
                    || !VoiceKeyStore.validMediaSecret(secret)) {
                throw new IllegalArgumentException("云端通话描述缺少身份或密钥");
            }
            URI relay = URI.create(relayURL);
            if (!"https".equalsIgnoreCase(relay.getScheme()) || relay.getHost() == null
                    || relay.getRawUserInfo() != null) {
                throw new IllegalArgumentException("云端通话 Relay 必须是无凭据的 HTTPS 地址");
            }
        }

        boolean same(Descriptor other) { return other != null && callUUID.equalsIgnoreCase(other.callUUID); }
    }

    private static JSONObject identity(JSONObject registration) throws Exception {
        return new JSONObject().put("device_id", registration.getString("device_id"))
                .put("agent_id", registration.getString("android_agent_id"))
                .put("device_secret", registration.getString("device_secret"));
    }

    private static String phase(String state) {
        return switch (state) {
            case "incoming" -> "ringing";
            case "dialing", "alerting" -> "connecting";
            case "active", "held" -> "active";
            case "ended" -> "ended";
            default -> "";
        };
    }

    private static void closeSocket(Object value) {
        if (value instanceof Closeable closeable) {
            try { closeable.close(); } catch (Exception ignored) {}
        }
    }

    @Override public void close() {
        synchronized (lock) {
            if (active != null) active.close();
            active = null;
            incomingIdentities.clear();
        }
    }
}
