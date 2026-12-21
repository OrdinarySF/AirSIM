package com.airsim.phonecontrol;

import org.json.JSONObject;
import java.lang.reflect.*;

/** Runs the actual manager without starting a socket, dial, or background executor. */
public final class CloudCallManagerTests {
    public static void main(String[] args) throws Exception {
        incomingIdentityUsesTelecomUUID();
        missedCallHistoryKeepsConnectionAndSIMFacts();
        RelayEgressGate.shared.enableAfterRestore();
        staleProofCannotAnswerAfterPeerChange();
        peerChangeDuringAnswer(false);
        peerChangeDuringAnswer(true);
        peerChangeDuringPCMStartup();
        localResolveRequiresCompleteIdentityAndCurrentPublishedCall();
        endedBeforeEventDrainStillReleasesOutgoing();
        callCanCompleteBeforeSessionCreation();
        lateOutgoingCannotBindUnownedSession("ended");
        lateOutgoingCannotBindUnownedSession("active");
        otherCallCannotEndOwnedSession();
        ownEndedClosesSession();
        droppedEndedClosesOnlyOwner();
        pendingDialBindsOnlyUniqueNewMatchingCall();
        cachedDialCannotRecreateEndedSession();
        oldMediaCannotRestartAfterPureLocalExit();
        invalidMediaNeverOpensSocket();
        media401RetriesThenStopsWithoutReplacingLiveSlot();
        successfulHandshakeResetsMedia401Window();
        voiceBindingScopeAndRotation();
        cloudVoiceRejectsBypassAndUntrustedPairings();
        outgoingAnswerPreparesMediaWithoutAnsweringTelecom();
        pendingAnswerCanRecoverWithSameIntent();
        answerIdentityExpiryAndTerminalAreRechecked();
        incomingAnswerDoesNotRepeatUnknownSideEffect();
        incomingAnswerSuccessIsDeduplicated();
        incomingAnswerWaitsForTheAudioBridge();
        audioBridgeRefusalReachesTheIPhoneAsAnswerUnavailable();
        audioBridgeProbeOutlastsAListenerRestart();
        incomingAnswerRechecksAfterAudioProbe();
        answerSocketReplayDoesNotRestartMedia();
        carrierActiveDoesNotWaitForPCMAndReplays();
        carrierEventBypassesBlockedPCMAndHTTP();
        carrierPollingRecoversDroppedEventWithoutPCM();
        pcmFailureReportsPhase(false);
        pcmFailureReportsPhase(true);
        cloudEarlyMediaTransitionsOnlyOnTelecomActive(0);
        cloudEarlyMediaTransitionsOnlyOnTelecomActive(1);
        cloudEarlyMediaTransitionsOnlyOnTelecomActive(2);
        cloudEarlyMediaTransitionsOnlyOnTelecomActive(3);
        System.out.println("CloudCallManagerTests passed");
    }

    private static JSONObject peerEvent(String event, String connection) {
        return new JSONObject().put("event", event).put("role", "iphone").put("connection_id", connection);
    }

    private static final class Peer {
        final Object session;
        final java.util.Queue<JSONObject> input = new java.util.ArrayDeque<>();
        final StandaloneWebSocket socket = new StandaloneWebSocket(() -> {
            JSONObject next = input.poll();
            if (next == null) throw new java.io.EOFException("fixture exhausted");
            return new StandaloneWebSocket.Message(1, next.toString().getBytes(java.nio.charset.StandardCharsets.UTF_8));
        });
        Peer(Fixture fixture) throws Exception {
            session = fixture.active();
            set(session, "webSocket", socket);
        }
        void send(JSONObject... frames) throws Exception {
            java.util.Collections.addAll(input, frames);
            readControl(session, socket);
        }
        JSONObject start(String id) throws Exception {
            // Reuse the iPhone nonce across reconnects. Android must replace its own challenge.
            send(mediaAnswer(answerCommand()).put("action", "voice_hello").put("connection_id", id)
                    .put("voice_i", PairingCrypto.base64URL(new byte[32])));
            JSONObject challenge = new JSONObject(socket.text.get(socket.text.size() - 1));
            return VoiceFixture.proof(mediaAnswer(answerCommand()).put("connection_id", id), challenge, socket.direction);
        }
        long acks() { return socket.text.stream().filter(v -> v.contains("answer_ok")).count(); }
    }

    private static void staleProofCannotAnswerAfterPeerChange() throws Exception {
        String old = java.util.UUID.randomUUID().toString(), replacement = java.util.UUID.randomUUID().toString();
        for (var event : new JSONObject[]{peerEvent("peer_connected", replacement), peerEvent("peer_disconnected", old),
                peerEvent("peer_disconnected", "")}) {
            int[] answers = {0};
            var call = new android.telecom.Call(android.telecom.Call.STATE_RINGING, 0, "5550100") {
                @Override public void answer(int videoState) { answers[0]++; super.answer(videoState); }
            };
            try (var f = new Fixture(CallRepository.add(call)); var g = new GatewayFixture(f)) {
                set(f.descriptor, "direction", "incoming");
                var executor = new QueuedExecutor();
                set(f.manager, "sessions", executor);
                Peer peer = new Peer(f);
                var stale = peer.start(old);
                peer.send(event, stale);
                check(answers[0] == 0 && peer.acks() == 0 && executor.tasks == 0 && field(peer.session, "voice") == null,
                        event.optString("event") + " allowed stale proof: answers=" + answers[0]
                                + " ack=" + peer.acks() + " PCM starts=" + executor.tasks);
                peer.send(peerEvent("peer_connected", replacement));
                var fresh = peer.start(replacement);
                check(!fresh.getString("voice_a").equals(stale.getString("voice_a")), "fresh Android challenge");
                peer.send(peerEvent("peer_disconnected", old), peerEvent("peer_connected", old),
                        peerEvent("peer_connected", replacement), stale.put("connection_id", replacement));
                check(answers[0] == 0 && peer.acks() == 0 && executor.tasks == 0, "retagged late proof");
                peer.send(fresh);
                check(answers[0] == 1 && peer.acks() == 1 && executor.tasks == 1, "replacement can answer");
                peer.send(peerEvent("peer_disconnected", old), peerEvent("peer_disconnected", replacement).put("role", "watch"));
                check((boolean)field(peer.session, "mediaStarted"), "other or stale peer must not stop current audio");
                peer.send(peerEvent("peer_disconnected", replacement));
                check(!(boolean)field(peer.session, "mediaStarted") && field(peer.session, "voice") == null, "stop active audio");
            } finally { CallRepository.remove(call); }
        }
    }

    private static void peerChangeDuringAnswer(boolean queuedOnMain) throws Exception {
        var worker = java.util.concurrent.Executors.newSingleThreadExecutor();
        var blocked = new java.util.concurrent.CountDownLatch(1);
        var release = new java.util.concurrent.CountDownLatch(1);
        var call = new android.telecom.Call(android.telecom.Call.STATE_RINGING, 0, "5550100");
        String old = java.util.UUID.randomUUID().toString(), replacement = java.util.UUID.randomUUID().toString();
        try (var f = new Fixture(CallRepository.add(call)); var g = new GatewayFixture(f)) {
            set(f.descriptor, "direction", "incoming");
            var executor = new QueuedExecutor();
            set(f.manager, "sessions", executor);
            set(f.manager, "answers", worker);
            Runnable hold = () -> {
                blocked.countDown();
                try { if (!release.await(3, java.util.concurrent.TimeUnit.SECONDS)) throw new AssertionError("timed out"); }
                catch (InterruptedException e) { throw new AssertionError(e); }
            };
            if (queuedOnMain) android.os.Handler.dispatcher = action -> { hold.run(); action.run(); };
            else set(g.gateway, "audioBridgeReady", (java.util.function.BooleanSupplier) () -> { hold.run(); return true; });
            Peer peer = new Peer(f);
            peer.send(peer.start(old));
            check(blocked.await(2, java.util.concurrent.TimeUnit.SECONDS), "answer preparation started");
            peer.send(peerEvent("peer_disconnected", old), peerEvent("peer_connected", replacement));
            JSONObject fresh = peer.start(replacement);
            release.countDown();
            worker.submit(() -> {}).get(2, java.util.concurrent.TimeUnit.SECONDS);
            check(call.getState() == android.telecom.Call.STATE_RINGING && peer.acks() == 0 && executor.tasks == 0
                    && peer.socket.frames.get() == 0, "cancel pending answer on peer change");
            peer.send(fresh);
            worker.submit(() -> {}).get(2, java.util.concurrent.TimeUnit.SECONDS);
            check(call.getState() == android.telecom.Call.STATE_ACTIVE && peer.acks() == 1 && executor.tasks == 1,
                    "current peer can answer after cancellation");
        } finally {
            release.countDown();
            android.os.Handler.dispatcher = Runnable::run;
            worker.shutdownNow();
            CallRepository.remove(call);
        }
    }

    private static void peerChangeDuringPCMStartup() throws Exception {
        var call = new android.telecom.Call(android.telecom.Call.STATE_ACTIVE, 1, "5550100");
        var worker = java.util.concurrent.Executors.newSingleThreadExecutor();
        String old = java.util.UUID.randomUUID().toString(), replacement = java.util.UUID.randomUUID().toString();
        try (var f = new Fixture(CallRepository.add(call)); var g = new GatewayFixture(f);
             var server = new java.net.ServerSocket(0, 1, java.net.InetAddress.getLoopbackAddress())) {
            set(f.manager, "pcmEndpoint", new java.net.InetSocketAddress(server.getInetAddress(), server.getLocalPort()));
            set(f.manager, "sessions", worker);
            Peer peer = new Peer(f);
            peer.send(peer.start(old));
            server.setSoTimeout(2000);
            try (var candidate = server.accept()) {
                candidate.setSoTimeout(1500);
                check(candidate.getInputStream().readNBytes(11).length == 11, "bridge awaiting READY");
                peer.send(peerEvent("peer_connected", replacement));
                check(candidate.getInputStream().read() == -1, "replaced candidate closed before READY");
                set(f.manager, "sessions", new QueuedExecutor());
                peer.send(peer.start(replacement));
                worker.submit(() -> {}).get(2, java.util.concurrent.TimeUnit.SECONDS);
                check(peer.acks() == 2 && (boolean)field(peer.session, "mediaStarted") && peer.socket.frames.get() == 0
                        && field(peer.session, "mediaPump") == null, "retired bridge cannot undo replacement");
            }
        } finally { worker.shutdownNow(); CallRepository.remove(call); }
    }

    private static JSONObject answerCommand() throws Exception {
        return new JSONObject().put("command_id", "44444444-4444-4444-8444-444444444444")
                .put("type", "call_control").put("action", "answer")
                .put("call", new JSONObject().put("call_id", "new-cloud-call")
                        .put("call_uuid", "11111111-1111-4111-8111-111111111111").put("generation", 1));
    }

    private static void outgoingAnswerPreparesMediaWithoutAnsweringTelecom() throws Exception {
        var call = new android.telecom.Call(android.telecom.Call.STATE_DIALING, 1, "5550100") {
            @Override public void answer(int videoState) { throw new AssertionError("outgoing must never answer Telecom"); }
        };
        String id = CallRepository.add(call);
        try (var f = new Fixture(id); var g = new GatewayFixture(f)) {
            var command = answerCommand();
            var result = g.gateway.executeMediaCommand(command, () -> true);
            check("completed".equals(result.optString("status")), "DIALING must prepare media: " + result);
            check(call.getState() == android.telecom.Call.STATE_DIALING, "media ACK must not fake ACTIVE");
            check(result.getJSONObject("result").optBoolean("media_prepared")
                    && !result.getJSONObject("result").optBoolean("answered"), "outgoing ACK is not a carrier answer");
            for (int state : new int[]{android.telecom.Call.STATE_CONNECTING, android.telecom.Call.STATE_SELECT_PHONE_ACCOUNT}) {
                call.setStateForTest(state);
                check("completed".equals(g.gateway.executeMediaCommand(command, () -> true).optString("status")), "outgoing preparation state " + state);
            }
            call.setStateForTest(android.telecom.Call.STATE_ACTIVE);
            check("completed".equals(g.gateway.executeMediaCommand(command, () -> true).optString("status")), "same intent recovers after ACTIVE");
        } finally { CallRepository.remove(call); }
    }

    private static void pendingAnswerCanRecoverWithSameIntent() throws Exception {
        var observation = CallRepository.observeOutgoing("5550100");
        var call = new android.telecom.Call(android.telecom.Call.STATE_DIALING, 1, "5550100");
        try (var f = new Fixture(""); var g = new GatewayFixture(f)) {
            set(f.descriptor, "outgoingObservation", observation);
            var command = answerCommand();
            check("call_not_ready".equals(g.gateway.executeMediaCommand(command, () -> true).optString("error")), "before Telecom binding must be pending");
            CallRepository.add(call);
            set(f.manager, "sessions", new QueuedExecutor());
            var socket = controlSocket(mediaAnswer(command)); set(f.active(), "webSocket", socket);
            readControl(f.active(), socket);
            check(socket.text.stream().anyMatch(v -> v.contains("answer_ok")), "pending preparation must recover through in-band same ID");
            check(CallRepository.id(call).equals(f.boundID()), "must bind only the observed outgoing call");
        } finally { observation.close(); CallRepository.remove(call); }
    }

    private static void answerIdentityExpiryAndTerminalAreRechecked() throws Exception {
        var call = new android.telecom.Call(android.telecom.Call.STATE_DIALING, 1, "5550100");
        String id = CallRepository.add(call);
        try (var f = new Fixture(id); var g = new GatewayFixture(f)) {
            var command = answerCommand();
            check("completed".equals(g.gateway.executeMediaCommand(command, () -> true).optString("status")), "preparation baseline");
            for (String field : new String[]{"call_id", "call_uuid", "generation"}) {
                var altered = new JSONObject(command.toString());
                altered.getJSONObject("call").put(field, field.equals("generation") ? 2 : "other-call");
                check("failed".equals(g.gateway.executeMediaCommand(altered, () -> true).optString("status")), "same ID cannot change " + field);
                altered.put("command_id", java.util.UUID.randomUUID().toString());
                check("call_mismatch".equals(g.gateway.executeMediaCommand(altered, () -> true).optString("error")), "new ID cannot bypass " + field);
            }
            check("failed".equals(g.gateway.executeMediaCommand(command, () -> false).optString("status")), "stale config cannot replay ACK");
            RelayEgressGate.shared.disableAndDrain(1000);
            check("failed".equals(g.gateway.executeMediaCommand(command, () -> true).optString("status")), "pure local denies media preparation");
            RelayEgressGate.shared.enableAfterRestore();
            // The prior media session belongs to the old egress generation.
            check("failed".equals(g.gateway.executeMediaCommand(command, () -> true).optString("status")), "restore cannot revive old generation");
        } finally { CallRepository.remove(call); RelayEgressGate.shared.enableAfterRestore(); }
        call = new android.telecom.Call(android.telecom.Call.STATE_ACTIVE, 1, "5550100"); id = CallRepository.add(call);
        try (var f = new Fixture(id); var g = new GatewayFixture(f)) {
            var command = answerCommand().put("expires_at", java.time.Instant.now().minusSeconds(1).toString());
            check("command_expired".equals(g.gateway.executeMediaCommand(command, () -> true).optString("error")), "expired command");
            command.remove("expires_at");
            check("command_expired".equals(g.gateway.executeMediaCommand(command, () -> true).optString("error")), "in-band cannot remove expiry");
            command.put("expires_at", java.time.Instant.now().plusSeconds(60).toString());
            check("command_expired".equals(g.gateway.executeMediaCommand(command, () -> true).optString("error")), "same intent cannot extend expiry");
            command = answerCommand().put("command_id", java.util.UUID.randomUUID().toString());
            check("completed".equals(g.gateway.executeMediaCommand(command, () -> true).optString("status")), "active preparation");
            var attempts = (java.util.Map<?, ?>)field(g.gateway, "answerAttempts");
            set(attempts.get(command.getString("command_id")), "expiresAt", java.time.Instant.now().minusSeconds(1));
            check("completed".equals(g.gateway.executeMediaCommand(command, () -> true).optString("status")),
                    "confirmed live media can reconnect after the command execution deadline");
            call.setStateForTest(android.telecom.Call.STATE_DISCONNECTING);
            check("call_ended".equals(g.gateway.executeMediaCommand(command, () -> true).optString("error")), "success cache cannot revive disconnecting call");
            CallRepository.remove(call);
            check("call_ended".equals(g.gateway.executeMediaCommand(command, () -> true).optString("error")), "removed Telecom call cannot ACK");
        } finally { CallRepository.remove(call); }
    }

    private static void incomingAnswerSuccessIsDeduplicated() throws Exception {
        int[] answers = {0};
        var call = new android.telecom.Call(android.telecom.Call.STATE_RINGING, 0, "5550100") {
            @Override public void answer(int videoState) { answers[0]++; super.answer(videoState); }
        };
        String id = CallRepository.add(call);
        try (var f = new Fixture(id); var g = new GatewayFixture(f)) {
            set(f.descriptor, "direction", "incoming");
            var command = answerCommand();
            // A client-supplied direction cannot turn a real incoming answer into a no-op.
            command.getJSONObject("call").put("direction", "outgoing");
            check("completed".equals(g.gateway.executeMediaCommand(command, () -> true).optString("status")), "incoming must actually answer");
            check("completed".equals(g.gateway.executeMediaCommand(command, () -> true).optString("status")) && answers[0] == 1, "incoming duplicate must not re-answer");
            var end = new JSONObject(command.toString()).put("command_id", java.util.UUID.randomUUID().toString()).put("action", "end");
            check("completed".equals(g.gateway.executeCloudCommand(end).optString("status")), "ordinary hangup still succeeds");
            check("call_ended".equals(g.gateway.executeMediaCommand(command, () -> true).optString("error")), "late incoming ACK cannot resurrect");
        } finally { CallRepository.remove(call); }
    }

    private static void incomingAnswerWaitsForTheAudioBridge() throws Exception {
        int[] answers = {0};
        var call = new android.telecom.Call(android.telecom.Call.STATE_RINGING, 0, "5550100") {
            @Override public void answer(int videoState) { answers[0]++; super.answer(videoState); }
        };
        String id = CallRepository.add(call);
        try (var f = new Fixture(id); var g = new GatewayFixture(f)) {
            set(f.descriptor, "direction", "incoming");
            set(g.gateway, "audioBridgeReady", (java.util.function.BooleanSupplier) () -> false);
            var command = answerCommand();
            var refused = g.gateway.executeMediaCommand(command, () -> true);
            check("failed".equals(refused.optString("status"))
                    && "audio_bridge_unavailable".equals(refused.optString("error")) && answers[0] == 0,
                    "no audio bridge: refuse without answering the carrier call");
            set(g.gateway, "audioBridgeReady", (java.util.function.BooleanSupplier) () -> true);
            check("completed".equals(g.gateway.executeMediaCommand(command, () -> true).optString("status")) && answers[0] == 1,
                    "refusal is not cached: the same queued answer works once the bridge is up");
        } finally { CallRepository.remove(call); }
    }

    private static void audioBridgeRefusalReachesTheIPhoneAsAnswerUnavailable() throws Exception {
        int[] answers = {0};
        var call = new android.telecom.Call(android.telecom.Call.STATE_RINGING, 0, "5550100") {
            @Override public void answer(int videoState) { answers[0]++; super.answer(videoState); }
        };
        String id = CallRepository.add(call);
        try (var f = new Fixture(id); var g = new GatewayFixture(f)) {
            set(f.descriptor, "direction", "incoming");
            set(g.gateway, "audioBridgeReady", (java.util.function.BooleanSupplier) () -> false);
            var executor = new QueuedExecutor(); set(f.manager, "sessions", executor);
            var callbacks = new java.util.ArrayDeque<Runnable>();
            set(f.manager, "answers", (java.util.concurrent.Executor) callbacks::add);
            Peer peer = new Peer(f);
            var proof = peer.start(java.util.UUID.randomUUID().toString());
            peer.send(proof);
            Runnable refused = callbacks.remove();
            refused.run();
            check(peer.socket.text.stream().anyMatch(v -> v.contains("\"answer_unavailable\"")
                    && v.contains("audio_bridge_unavailable")), "the iPhone learns why Android refused");
            check(peer.socket.text.stream().noneMatch(v -> v.contains("action_error") || v.contains("answer_ok")),
                    "no generic error and no answer ACK");
            check(answers[0] == 0 && executor.tasks == 0, "no carrier answer and no PCM loop");

            check(field(peer.session, "voice") == null && field(peer.session, "pendingAnswer") == null,
                    "terminal refusal immediately revokes the challenge and pending answer");
            // No peer_disconnected event. Neither a late callback nor a repeated proof can retry this refusal.
            set(g.gateway, "audioBridgeReady", (java.util.function.BooleanSupplier) () -> true);
            peer.send(proof);
            if (!callbacks.isEmpty()) callbacks.remove().run();
            refused.run();
            check(answers[0] == 0 && peer.acks() == 0 && executor.tasks == 0 && peer.socket.frames.get() == 0,
                    "bridge recovery after refusal: answers=" + answers[0] + " ACK=" + peer.acks() + " PCM=" + executor.tasks);

            String replacement = java.util.UUID.randomUUID().toString();
            peer.send(peerEvent("peer_connected", replacement));
            var fresh = peer.start(replacement);
            peer.send(fresh);
            refused.run();
            peer.send(proof.put("connection_id", replacement));
            callbacks.remove().run();
            check(callbacks.isEmpty() && answers[0] == 1 && peer.acks() == 1 && executor.tasks == 1,
                    "a late refusal cannot revoke a newly authenticated peer");
        } finally { CallRepository.remove(call); }
    }

    /** The bridge listener restarts with a 250 ms backoff; one failed probe is not a dead bridge. */
    private static void audioBridgeProbeOutlastsAListenerRestart() {
        int[] probes = {0};
        check(StandaloneAgentGateway.probeWithRetries(() -> ++probes[0] == 3, 3, 1) && probes[0] == 3,
                "a listener back on the third probe is ready");
        probes[0] = 0;
        check(!StandaloneAgentGateway.probeWithRetries(() -> { probes[0]++; return false; }, 3, 1) && probes[0] == 3,
                "a dead bridge is refused after three probes");
        probes[0] = 0;
        long started = System.nanoTime();
        check(StandaloneAgentGateway.probeWithRetries(() -> { probes[0]++; return true; }, 3, 5_000) && probes[0] == 1
                && System.nanoTime() - started < 1_000_000_000L, "a ready bridge is probed once and never waits");
    }

    private static void incomingAnswerRechecksAfterAudioProbe() throws Exception {
        for (String change : new String[]{"expired", "configuration", "ended", "active", "replaced"}) {
            int[] answers = {0};
            boolean[] current = {true};
            var call = new android.telecom.Call(android.telecom.Call.STATE_RINGING, 0, "5550100") {
                @Override public void answer(int videoState) { answers[0]++; super.answer(videoState); }
            };
            String id = CallRepository.add(call);
            try (var f = new Fixture(id); var g = new GatewayFixture(f)) {
                set(f.descriptor, "direction", "incoming");
                var command = answerCommand();
                set(g.gateway, "audioBridgeReady", (java.util.function.BooleanSupplier) () -> {
                    try {
                        switch (change) {
                            case "expired" -> {
                                var attempts = (java.util.Map<?, ?>)field(g.gateway, "answerAttempts");
                                set(attempts.get(command.getString("command_id")), "expiresAt", java.time.Instant.now().minusSeconds(1));
                            }
                            case "configuration" -> current[0] = false;
                            case "ended" -> call.setStateForTest(android.telecom.Call.STATE_DISCONNECTED);
                            case "active" -> call.setStateForTest(android.telecom.Call.STATE_ACTIVE);
                            case "replaced" -> set(f.descriptor, "generation", 2L);
                        }
                        return true;
                    } catch (Exception error) { throw new AssertionError(error); }
                });
                var result = g.gateway.executeMediaCommand(command, () -> current[0]);
                String expected = switch (change) {
                    case "expired" -> "command_expired";
                    case "configuration" -> "command_configuration_changed";
                    case "ended" -> "call_ended";
                    case "replaced" -> "call_mismatch";
                    default -> "";
                };
                check(expected.equals(result.optString("error")) && answers[0] == 0,
                        "must recheck " + change + " after waiting for the bridge, without another answer");
                if (change.equals("active")) check("completed".equals(result.optString("status")),
                        "an already active call confirms without answering again");
            } finally { CallRepository.remove(call); }
        }
    }

    private static void incomingAnswerDoesNotRepeatUnknownSideEffect() throws Exception {
        int[] answers = {0};
        var call = new android.telecom.Call(android.telecom.Call.STATE_RINGING, 0, "5550100") {
            @Override public void answer(int videoState) { answers[0]++; throw new IllegalStateException("synthetic uncertain dispatch"); }
        };
        String id = CallRepository.add(call);
        try (var f = new Fixture(id); var g = new GatewayFixture(f)) {
            set(f.descriptor, "direction", "incoming");
            var command = answerCommand();
            var replay = mediaAnswer(command).put("command_id", java.util.UUID.randomUUID().toString());
            var socket = controlSocket(mediaAnswer(command), replay);
            set(f.active(), "webSocket", socket);
            readControl(f.active(), socket);
            check(socket.text.stream().filter(v -> v.contains("action_error")).count() == 2 && answers[0] == 1,
                    "a changed command ID cannot replay an uncertain answer");
            call.setStateForTest(android.telecom.Call.STATE_ACTIVE);
            check("completed".equals(g.gateway.executeMediaCommand(command, () -> true).optString("status")) && answers[0] == 1, "later ACTIVE confirms same intent without second answer");
        } finally { CallRepository.remove(call); }
    }

    private static StandaloneWebSocket controlSocket(JSONObject... commands) throws Exception {
        return VoiceFixture.controlSocket(commands);
    }

    private static void voiceBindingScopeAndRotation() throws Exception {
        var context = new android.content.Context();
        VoiceFixture.trust(context);
        String relay = "https://example.invalid";
        try (var key = VoiceKeyStore.trusted(context.reopen(), "https://EXAMPLE.invalid:443/")) {
            check(key.root().length == 32, "same effective HTTPS origin");
        }
        for (String altered : new String[]{"http://example.invalid", "https://elsewhere.invalid", relay + ":18443",
                relay + "/unrelated", relay + "?redirect", "https://user@example.invalid"}) {
            try (var unexpected = VoiceKeyStore.trusted(context, altered)) {
                throw new AssertionError("relay mismatch");
            } catch (java.security.GeneralSecurityException expected) { }
        }
        var registration = new StandaloneAgentStore(context).registration();
        VoiceKeyStore.registrationChanged(context, registration, new JSONObject(registration.toString())
                .put("relay_url", relay + ":443/").put("voip_token", "changed"));
        check(VoiceKeyStore.state(context).trusted(), "token refresh preserves binding");
        VoiceKeyStore.registrationChanged(context, registration, new JSONObject(registration.toString())
                .put("device_id", "new-device"));
        try { VoiceKeyStore.state(context); throw new AssertionError("stale trust"); }
        catch (java.security.GeneralSecurityException expected) { }
        VoiceFixture.stage(context);
        try { VoiceKeyStore.trust(context, "stale-dialog"); throw new AssertionError("stale dialog"); }
        catch (java.security.GeneralSecurityException expected) { }
        check(!VoiceKeyStore.state(context).trusted(), "fresh pairing always needs a new confirmation");
    }

    private static void cloudVoiceRejectsBypassAndUntrustedPairings() throws Exception {
        for (String path : new String[]{"legacy", "unknown", "untrusted", "plaintext", "revoked"}) {
            int[] answers = {0};
            var call = new android.telecom.Call(android.telecom.Call.STATE_RINGING, 0, "5550100") {
                @Override public void answer(int videoState) { answers[0]++; }
            };
            String id = CallRepository.add(call);
            try (var f = new Fixture(id); var g = new GatewayFixture(f)) {
                var context = (android.content.Context) field(f.manager, "context");
                set(f.descriptor, "direction", "incoming");
                check("failed".equals(g.gateway.executeCloudCommand(answerCommand()).optString("status")),
                        "HTTP answer must not answer Telecom");
                check("failed".equals(g.gateway.executeCloudCommand(answerCommand().put("action", "dial")).optString("status")),
                        "call_control cannot impersonate dial");
                if ("untrusted".equals(path)) VoiceFixture.stage(context);
                if ("unknown".equals(path)) VoiceWrappingKey.delete();
                if ("revoked".equals(path)) {
                    VoiceKeyStore.forget(context);
                    check(f.active() == null, "forget tears down cloud calls");
                    continue;
                }
                Object session = f.active();
                var executor = new QueuedExecutor();
                set(f.manager, "sessions", executor);
                var owner = switch (path) {
                    case "legacy" -> new StandaloneWebSocket(() -> new StandaloneWebSocket.Message(1,
                            mediaAnswer(answerCommand()).toString().getBytes(java.nio.charset.StandardCharsets.UTF_8)));
                    case "plaintext" -> new StandaloneWebSocket(() -> new StandaloneWebSocket.Message(2, new byte[320]));
                    default -> controlSocket(mediaAnswer(answerCommand()));
                };
                set(session, "webSocket", owner);
                readControl(session, owner);
                check(owner.text.stream().anyMatch(v -> v.contains("voice_error"))
                        && answers[0] == 0 && executor.tasks == 0 && owner.frames.get() == 0, "unsafe " + path);
            } finally { CallRepository.remove(call); }
        }
    }

    private static JSONObject mediaAnswer(JSONObject command) throws Exception {
        return new JSONObject(command.getJSONObject("call").toString())
                .put("command_id", command.getString("command_id")).put("action", "answer")
                .put("early_media_version", 1);
    }

    private static void readControl(Object session, StandaloneWebSocket socket) throws Exception {
        socket.direction = (String) field(field(session, "descriptor"), "direction");
        var read = session.getClass().getDeclaredMethod("readLoop", StandaloneWebSocket.class); read.setAccessible(true);
        try { read.invoke(session, socket); }
        catch (InvocationTargetException error) {
            if (!(error.getCause() instanceof java.io.EOFException)) throw error;
        }
    }

    private static void answerSocketReplayDoesNotRestartMedia() throws Exception {
        var call = new android.telecom.Call(android.telecom.Call.STATE_DIALING, 1, "5550100");
        String id = CallRepository.add(call);
        try (var f = new Fixture(id); var g = new GatewayFixture(f)) {
            var executor = new QueuedExecutor(); set(f.manager, "sessions", executor);
            var command = answerCommand();
            // A verified media retry shares the first answer intent.
            check("completed".equals(g.gateway.executeMediaCommand(command, () -> true).optString("status")), "verified preparation");
            Object session = f.active();
            var legacy = mediaAnswer(command); legacy.remove("early_media_version");
            var socket = controlSocket(legacy, legacy); set(session, "webSocket", socket);
            readControl(session, socket);
            check(socket.text.stream().filter(v -> v.contains("answer_ok")).count() == 2, "media duplicate ACK");
            check(!(boolean)field(session, "earlyMediaAccepted"), "legacy client must not enable early media");
            check(executor.tasks == 1, "duplicate answer must not spawn another PCM loop");
            // Match the real reconnect loop, which clears mediaStarted for a new socket.
            set(session, "mediaStarted", false);
            var attempts = (java.util.Map<?, ?>)field(g.gateway, "answerAttempts");
            set(attempts.get(command.getString("command_id")), "expiresAt", java.time.Instant.now().minusSeconds(1));
            socket = controlSocket(mediaAnswer(command)); set(session, "webSocket", socket);
            readControl(session, socket);
            check(socket.text.stream().anyMatch(v -> v.contains("answer_ok")) && executor.tasks == 2,
                    "same confirmed ID restores the new media socket after command expiry");
            call.setStateForTest(android.telecom.Call.STATE_DISCONNECTED);
            var late = controlSocket(mediaAnswer(command)); set(session, "webSocket", late);
            readControl(session, late);
            check(late.text.stream().noneMatch(v -> v.contains("answer_ok")) && executor.tasks == 2, "late success cannot restart media");
        } finally { CallRepository.remove(call); }
    }

    static final class GatewayFixture implements AutoCloseable {
        final Field mediaSingleton, gatewaySingleton;
        final Object previousMedia, previousGateway;
        final StandaloneAgentGateway gateway;
        GatewayFixture(Fixture f) throws Exception {
            mediaSingleton = StandaloneCloudMediaManager.class.getDeclaredField("instance"); mediaSingleton.setAccessible(true);
            gatewaySingleton = StandaloneAgentGateway.class.getDeclaredField("instance"); gatewaySingleton.setAccessible(true);
            previousMedia = mediaSingleton.get(null); previousGateway = gatewaySingleton.get(null);
            var context = new android.content.Context();
            context.setSystemService(android.app.role.RoleManager.class, new android.app.role.RoleManager());
            var ctor = StandaloneAgentGateway.class.getDeclaredConstructor(android.content.Context.class); ctor.setAccessible(true);
            gateway = ctor.newInstance(context);
            // Tests never reach the real 127.0.0.1:7580 bridge; individual cases turn it off.
            set(gateway, "audioBridgeReady", (java.util.function.BooleanSupplier) () -> true);
            mediaSingleton.set(null, f.manager); gatewaySingleton.set(null, gateway);
        }
        public void close() throws Exception {
            mediaSingleton.set(null, previousMedia); gatewaySingleton.set(null, previousGateway);
        }
    }

    private static void incomingIdentityUsesTelecomUUID() throws Exception {
        String id = java.util.UUID.randomUUID().toString();
        var registration = new JSONObject().put("relay_url", "https://relay.example.test");
        var descriptor = Class.forName("com.airsim.phonecontrol.StandaloneCloudMediaManager$Descriptor");
        var incoming = descriptor.getDeclaredMethod("incoming", JSONObject.class, String.class);
        incoming.setAccessible(true);
        var first = incoming.invoke(null, registration, id);
        var second = incoming.invoke(null, registration, id);
        check(id.equals(field(first, "callID")) && id.equals(field(first, "callUUID")), "LAN and APNs share Telecom UUID");
        check(field(first, "callUUID").equals(field(second, "callUUID")), "Recreating descriptor cannot split one carrier call");
        var legacy = incoming.invoke(null, registration, "legacy-id");
        check(field(legacy, "callID").equals("legacy-id"), "Legacy control identity stays unchanged");
        check(java.util.UUID.fromString((String) field(legacy, "callUUID")) != null, "Legacy still gets valid CallKit UUID");
    }

    private static long activeCount(StandaloneWebSocket socket) {
        return socket.text.stream().filter(v -> v.contains("\"status\":\"active\"")).count();
    }

    private static void carrierActiveDoesNotWaitForPCMAndReplays() throws Exception {
        var call = new android.telecom.Call(android.telecom.Call.STATE_DIALING, 1, "5550100");
        String id = CallRepository.add(call);
        try (var f = new Fixture(id); var g = new GatewayFixture(f)) {
            var executor = new QueuedExecutor();
            set(f.manager, "sessions", executor); // PCM never runs or becomes ready.
            Object session = f.active();
            var owner = controlSocket(mediaAnswer(answerCommand()));
            set(session, "webSocket", owner);
            readControl(session, owner);
            check(activeCount(owner) == 0, "answer_ok while dialing is not carrier ACTIVE");
            call.setStateForTest(android.telecom.Call.STATE_ACTIVE);
            var replay = controlSocket(mediaAnswer(answerCommand()));
            set(session, "webSocket", replay);
            readControl(session, replay);
            check(activeCount(replay) == 1, "reconnected client must recover carrier ACTIVE without PCM READY");
            var fact = replay.text.stream().map(JSONObject::new).filter(v -> "active".equals(v.optString("status"))).findFirst().orElseThrow();
            check("new-cloud-call".equals(fact.optString("call_id"))
                    && field(f.descriptor, "callUUID").equals(fact.optString("call_uuid"))
                    && fact.optLong("generation") == 1, "carrier fact carries exact session identity");
            check(field(session, "pcm") == null, "ACTIVE does not claim PCM is ready");
            call.setStateForTest(android.telecom.Call.STATE_DISCONNECTED);
            var late = controlSocket(mediaAnswer(answerCommand()));
            set(session, "webSocket", late);
            readControl(session, late);
            check(activeCount(late) == 0, "ended call cannot replay ACTIVE");
        } finally { CallRepository.remove(call); }
    }

    private static void carrierEventBypassesBlockedPCMAndHTTP() throws Exception {
        RuntimeMode.standalone = true;
        var call = new android.telecom.Call(android.telecom.Call.STATE_DIALING, 1, "5550100");
        String id = CallRepository.add(call);
        var threads = java.util.concurrent.Executors.newCachedThreadPool();
        try (var f = new Fixture(id); var g = new GatewayFixture(f);
             var server = new java.net.ServerSocket(0, 1, java.net.InetAddress.getLoopbackAddress())) {
            set(f.manager, "pcmEndpoint", new java.net.InetSocketAddress(server.getInetAddress(), server.getLocalPort()));
            set(f.manager, "sessions", new QueuedExecutor());
            Object session = f.active();
            var owner = controlSocket(mediaAnswer(answerCommand()));
            set(session, "webSocket", owner);
            readControl(session, owner);
            var run = session.getClass().getDeclaredMethod("runPCM", StandaloneWebSocket.class, long.class); run.setAccessible(true);
            var pump = threads.submit(() -> { try { run.invoke(session, owner, field(session, "pcmEpoch")); } catch (Exception e) { throw new RuntimeException(e); } });
            server.setSoTimeout(3000);
            try (var bridge = server.accept()) {
                check(new String(bridge.getInputStream().readNBytes(11), java.nio.charset.StandardCharsets.US_ASCII).equals("AIRSIMRX01\n"), "early PCM handshake begins");
                // Do not send AIRSIMREADY: the PCM thread is blocked while Telecom connects.
                call.setStateForTest(android.telecom.Call.STATE_ACTIVE);
                f.relay.failCallState = true;
                try { f.manager.handleCallEvent(registration(), event(id, "outgoing", "active"), f.relay); }
                catch (java.io.IOException expected) {}
                check(activeCount(owner) == 1, "carrier ACTIVE must precede blocked audio and failed HTTP");
                f.relay.failCallState = false;
                f.manager.handleCallEvent(registration(), event(id, "outgoing", "active"), f.relay);
                check(activeCount(owner) == 1, "duplicate carrier event must not restart iPhone audio");
                f.manager.handleCallEvent(registration(), event("other-call", "outgoing", "active"), f.relay);
                check(activeCount(owner) == 1, "another call cannot promote current session");
                // A stale queued active event must recheck the actual carrier state.
                call.setStateForTest(android.telecom.Call.STATE_DISCONNECTED);
                var replacement = controlSocket(mediaAnswer(answerCommand()));
                set(session, "webSocket", replacement);
                f.manager.handleCallEvent(registration(), event(id, "outgoing", "active"), f.relay);
                check(activeCount(replacement) == 0, "late event cannot revive ended carrier call");
                ((java.io.Closeable)session).close();
            }
            pump.get(3, java.util.concurrent.TimeUnit.SECONDS);
        } finally { CallRepository.remove(call); RuntimeMode.standalone = false; threads.shutdownNow(); threads.awaitTermination(3, java.util.concurrent.TimeUnit.SECONDS); }
    }

    private static void pcmFailureReportsPhase(boolean handshake) throws Exception {
        BridgeLog.messages.clear();
        var call = new android.telecom.Call(android.telecom.Call.STATE_ACTIVE, 1, "5550100");
        String id = CallRepository.add(call);
        var threads = java.util.concurrent.Executors.newSingleThreadExecutor();
        try (var f = new Fixture(id); var g = new GatewayFixture(f);
             var server = new java.net.ServerSocket(0, 1, java.net.InetAddress.getLoopbackAddress())) {
            set(f.manager, "pcmEndpoint", new java.net.InetSocketAddress(server.getInetAddress(), server.getLocalPort()));
            if (!handshake) server.close();
            Object session = f.active();
            var owner = controlSocket(mediaAnswer(answerCommand()));
            set(session, "webSocket", owner);
            set(f.manager, "sessions", new QueuedExecutor());
            readControl(session, owner);
            owner.text.clear();
            set(session, "carrierActiveOwner", null);
            var run = session.getClass().getDeclaredMethod("runPCM", StandaloneWebSocket.class, long.class); run.setAccessible(true);
            var pump = threads.submit(() -> { try { run.invoke(session, owner, field(session, "pcmEpoch")); } catch (Exception e) { throw new RuntimeException(e); } });
            try {
                if (handshake) {
                    server.setSoTimeout(3000);
                    try (var socket = server.accept()) {
                        socket.setSoTimeout(3000);
                        check(socket.getInputStream().readNBytes(11).length == 11, "PCM handshake requested");
                        socket.getOutputStream().write("NOT_PCM_RDY".getBytes(java.nio.charset.StandardCharsets.US_ASCII));
                    }
                }
                String phase = handshake ? "handshake" : "connect";
                await(() -> BridgeLog.messages.stream().anyMatch(m -> m.contains("standalone_pcm_start_failed phase=" + phase)),
                        "failure diagnosis must distinguish " + phase);
                check(activeCount(owner) == 1, "diagnostic failure must preserve independent carrier state");
                check(owner.frames.get() == 0, "failed PCM cannot fabricate audio");
            } finally { ((java.io.Closeable)session).close(); }
            pump.get(3, java.util.concurrent.TimeUnit.SECONDS);
        } finally { CallRepository.remove(call); threads.shutdownNow(); threads.awaitTermination(3, java.util.concurrent.TimeUnit.SECONDS); }
    }

    private static void carrierPollingRecoversDroppedEventWithoutPCM() throws Exception {
        var call = new android.telecom.Call(android.telecom.Call.STATE_ACTIVE, 1, "5550100");
        String id = CallRepository.add(call);
        var threads = java.util.concurrent.Executors.newSingleThreadExecutor();
        try (var f = new Fixture(id); var g = new GatewayFixture(f);
             var server = new java.net.ServerSocket(0, 1, java.net.InetAddress.getLoopbackAddress())) {
            set(f.manager, "pcmEndpoint", new java.net.InetSocketAddress(server.getInetAddress(), server.getLocalPort()));
            Object session = f.active();
            var owner = controlSocket(mediaAnswer(answerCommand()));
            set(session, "webSocket", owner);
            set(f.manager, "sessions", new QueuedExecutor());
            readControl(session, owner);
            owner.text.clear();
            set(session, "carrierActiveOwner", null);
            var run = session.getClass().getDeclaredMethod("runPCM", StandaloneWebSocket.class, long.class); run.setAccessible(true);
            var pump = threads.submit(() -> { try { run.invoke(session, owner, field(session, "pcmEpoch")); } catch (Exception e) { throw new RuntimeException(e); } });
            server.setSoTimeout(3000);
            try (var bridge = server.accept()) {
                await(() -> activeCount(owner) == 1, "PCM polling recovers missing carrier event before READY");
                check(owner.frames.get() == 0 && field(session, "pcm") == null, "no audio fabricated while bridge handshake blocks");
                RelayEgressGate.shared.disableAndDrain(1000);
                RelayEgressGate.shared.enableAfterRestore();
                var replacement = controlSocket(mediaAnswer(answerCommand()));
                set(session, "webSocket", replacement);
                f.manager.handleCallEvent(registration(), event(id, "outgoing", "active"), f.relay);
                check(activeCount(replacement) == 0, "old relay generation cannot publish after configuration restore");
                ((java.io.Closeable)session).close();
            }
            pump.get(3, java.util.concurrent.TimeUnit.SECONDS);
        } finally { CallRepository.remove(call); RelayEgressGate.shared.enableAfterRestore(); threads.shutdownNow(); threads.awaitTermination(3, java.util.concurrent.TimeUnit.SECONDS); }
    }

    private static void cloudEarlyMediaTransitionsOnlyOnTelecomActive(int scenario) throws Exception {
        RuntimeMode.standalone = true;
        var call = new android.telecom.Call(android.telecom.Call.STATE_DIALING, 1, "5550100");
        String id = CallRepository.add(call);
        var threads = java.util.concurrent.Executors.newCachedThreadPool();
        var hellos = new java.util.concurrent.CopyOnWriteArrayList<String>();
        var testClock = new java.util.concurrent.atomic.AtomicLong(1);
        var duplexWaiting = new java.util.concurrent.CountDownLatch(1);
        var allowDuplex = new java.util.concurrent.CountDownLatch(1);
        try (var f = new Fixture(id); var g = new GatewayFixture(f);
             var server = new java.net.ServerSocket(0, 2, java.net.InetAddress.getLoopbackAddress())) {
            set(f.manager, "pcmEndpoint", new java.net.InetSocketAddress(server.getInetAddress(), server.getLocalPort()));
            set(f.manager, "sessions", new QueuedExecutor());
            if (scenario == 3) set(f.manager, "pcmClock", (java.util.function.LongSupplier)testClock::get);
            Object session = f.active();
            var owner = controlSocket(mediaAnswer(answerCommand()));
            set(session, "webSocket", owner);
            var eligible = session.getClass().getDeclaredMethod("earlyEligible"); eligible.setAccessible(true);
            check(!(boolean)eligible.invoke(session), "old client cannot open early media");
            readControl(session, owner);
            check((boolean)field(session, "mediaStarted") && owner.text.stream().anyMatch(v -> v.contains("answer_ok")),
                    "real gateway handshake must start media while DIALING");
            // The queued start keeps the fixture deterministic; PCM pump workers
            // below use real threads after the real control path has admitted it.
            set(f.manager, "sessions", threads);
            check((boolean)eligible.invoke(session), "generic standalone outgoing is eligible");
            var other = new android.telecom.Call(android.telecom.Call.STATE_RINGING, 0, "5550199");
            CallRepository.add(other);
            check(!(boolean)eligible.invoke(session), "global carrier source cannot mix a second call");
            CallRepository.remove(other);
            threads.submit(() -> {
                try {
                    for (int index=0; index<2; index++) {
                        final java.net.Socket socket = server.accept();
                        final int attempt = index;
                        threads.submit(() -> {
                            try (socket) {
                                hellos.add(new String(socket.getInputStream().readNBytes(11), java.nio.charset.StandardCharsets.US_ASCII));
                                if (attempt == 1 && scenario != 0) {
                                    duplexWaiting.countDown();
                                    allowDuplex.await();
                                    if (scenario == 3) {
                                        testClock.addAndGet(46_000_000_000L);
                                        return; // Fail the handshake after the bounded retry deadline.
                                    }
                                }
                                socket.getOutputStream().write("AIRSIMREADY".getBytes(java.nio.charset.StandardCharsets.US_ASCII));
                                for (int n=0;n<100;n++) {
                                    socket.getOutputStream().write(new byte[320]); socket.getOutputStream().flush(); Thread.sleep(20);
                                }
                            } catch (Exception expectedOnClose) {}
                        });
                    }
                } catch (Exception expectedOnClose) {}
            });
            var run = session.getClass().getDeclaredMethod("runPCM", StandaloneWebSocket.class, long.class); run.setAccessible(true);
            var pump = threads.submit(() -> { try { run.invoke(session, owner, field(session, "pcmEpoch")); } catch (Exception e) { throw new RuntimeException(e); } });
            await(() -> owner.frames.get()>0, "early downlink frame");
            check(hellos.get(0).equals("AIRSIMRX01\n"), "early bridge must be recvonly");
            check(owner.text.stream().anyMatch(v -> v.contains("early_media_ready_v1")), "capability ACK required");
            check(owner.text.stream().noneMatch(v -> v.contains("\"status\":\"active\"")), "PCM READY cannot manufacture ACTIVE");
            call.setStateForTest(android.telecom.Call.STATE_ACTIVE);
            await(() -> hellos.size()==2 && owner.text.stream().anyMatch(v -> v.contains("\"status\":\"active\"")), "active duplex transition");
            check(hellos.get(1).equals("AIRSIMPCM1\n"), "active must reopen duplex bridge");
            if (scenario != 0) {
                check(duplexWaiting.await(2, java.util.concurrent.TimeUnit.SECONDS), "duplex handshake held at backend");
                check(RemoteCallAudioScope.SHARED.ownsCall(id), "live cloud control must retain owner while duplex is starting");
                check(field(session, "pcm") == null, "recovery ownership must not pretend PCM is ready");
                if (scenario == 3) {
                    allowDuplex.countDown();
                    pump.get(3, java.util.concurrent.TimeUnit.SECONDS);
                    check(!RemoteCallAudioScope.SHARED.ownsCall(id), "exhausted PCM retry budget releases recovery owner");
                    check(RemoteCallHangupGuard.lostCalls.contains(id), "exhausted recovery still arms real-loss cleanup");
                }
                if (scenario == 1) {
                    allowDuplex.countDown();
                    await(() -> { try { return field(session, "pcm") != null; } catch (Exception e) { throw new RuntimeException(e); } }, "duplex recovery");
                    check(RemoteCallAudioScope.SHARED.ownsCall(id), "recovered PCM keeps call ownership");
                }
            }
            ((java.io.Closeable)session).close();
            check(!RemoteCallAudioScope.SHARED.ownsCall(id), "session close releases PCM and recovery owners");
            allowDuplex.countDown();
            pump.get(3, java.util.concurrent.TimeUnit.SECONDS);
            check(field(session, "pcm")==null, "terminal must release bridge");
        } finally { allowDuplex.countDown(); CallRepository.remove(call); RuntimeMode.standalone=false; threads.shutdownNow(); threads.awaitTermination(3, java.util.concurrent.TimeUnit.SECONDS); }
    }
    private static void await(java.util.function.BooleanSupplier ready, String description) throws Exception {
        long until=System.nanoTime()+3_000_000_000L;
        while(!ready.getAsBoolean() && System.nanoTime()<until) Thread.sleep(10);
        check(ready.getAsBoolean(), description);
    }

    private static void localResolveRequiresCompleteIdentityAndCurrentPublishedCall() throws Exception {
        var instance = StandaloneCloudMediaManager.class.getDeclaredField("instance");
        instance.setAccessible(true);
        Object previous = instance.get(null);
        var owner = new android.telecom.Call(android.telecom.Call.STATE_RINGING, 0, "5550100");
        String ownerID = CallRepository.add(owner);
        try (var f = new Fixture(ownerID)) {
            instance.set(null, f.manager);
            var constructor = StandaloneAgentGateway.class.getDeclaredConstructor(android.content.Context.class);
            constructor.setAccessible(true);
            var gateway = constructor.newInstance(new android.content.Context());
            var published = new JSONObject().put("id", "local-owner").put("android_id", ownerID)
                    .put("state", "incoming");
            set(gateway, "activeCall", published);
            var identity = new JSONObject().put("call_id", "new-cloud-call")
                    .put("call_uuid", "11111111-1111-4111-8111-111111111111").put("generation", "1");
            var response = gateway.forward("POST", "/api/calls/resolve", identity.toString());
            check(response.status() == 200 && "local-owner".equals(new JSONObject(response.payload())
                    .getJSONObject("active").getString("id")), "resolve must return the owned local identity");
            for (String key : new String[] { "call_id", "call_uuid", "generation" }) {
                var incomplete = new JSONObject(identity.toString()); incomplete.remove(key);
                check(gateway.forward("POST", "/api/calls/resolve", incomplete.toString()).status() == 409,
                        "missing identity field accepted: " + key);
            }
            for (String key : new String[] { "call_id", "call_uuid", "generation" }) {
                var stale = new JSONObject(identity.toString()); stale.put(key, "2");
                check(gateway.forward("POST", "/api/calls/resolve", stale.toString()).status() == 409,
                        "incorrect identity field accepted: " + key);
            }
            for (Object generation : new Object[] { JSONObject.NULL, true, 1.5, "bad", "9223372036854775808", "0", "-1" }) {
                var invalid = new JSONObject(identity.toString()); invalid.put("generation", generation);
                check(gateway.forward("POST", "/api/calls/resolve", invalid.toString()).status() == 409,
                        "invalid generation accepted: " + generation);
            }
            published.put("android_id", "replacement-call");
            check(gateway.forward("POST", "/api/calls/resolve", identity.toString()).status() == 409,
                    "old mapping resolved replacement call");
            set(gateway, "activeCall", null);
            check(gateway.forward("POST", "/api/calls/resolve", identity.toString()).status() == 409,
                    "ended mapping still resolved");
        } finally { instance.set(null, previous); CallRepository.remove(owner); }
    }

    private static void missedCallHistoryKeepsConnectionAndSIMFacts() throws Exception {
        var ctor = StandaloneAgentGateway.class.getDeclaredConstructor(android.content.Context.class);
        ctor.setAccessible(true);
        var gateway = ctor.newInstance(new android.content.Context());
        var apply = StandaloneAgentGateway.class.getDeclaredMethod("applyCallEvent", JSONObject.class);
        apply.setAccessible(true);
        var history = StandaloneAgentGateway.class.getDeclaredField("callHistory"); history.setAccessible(true);
        for (int index = 0; index < 3; index++) {
            String direction = index == 2 ? "outgoing" : "incoming";
            var event = new JSONObject().put("call_id", "history-" + index).put("direction", direction)
                    .put("state", index == 2 ? "dialing" : "incoming").put("slot_index", index % 2);
            apply.invoke(gateway, event);
            if (index == 1) apply.invoke(gateway, new JSONObject(event.toString()).put("state", "active"));
            apply.invoke(gateway, new JSONObject(event.toString()).put("state", "ended"));
        }
        var replacement = new JSONObject().put("call_id", "replacement").put("direction", "incoming").put("state", "incoming");
        apply.invoke(gateway, replacement);
        apply.invoke(gateway, new JSONObject().put("call_id", "history-0").put("state", "ended"));
        check(field(gateway, "activeCall") != null, "late terminal cleared replacement call");
        var records = (org.json.JSONArray) history.get(gateway);
        check(records.length() == 3, "late terminal wrote false history");
        check(records.getJSONObject(0).optBoolean("missed"), "unanswered incoming missing from history");
        check(!records.getJSONObject(1).optBoolean("missed") && records.getJSONObject(1).has("connected_at"), "answered call marked missed");
        check(!records.getJSONObject(2).optBoolean("missed"), "outgoing call marked missed");
        check(records.getJSONObject(0).optInt("slot_index", -1) == 0 && records.getJSONObject(1).optInt("slot_index", -1) == 1, "history lost SIM slots");
    }

    private static void oldMediaCannotRestartAfterPureLocalExit() throws Exception {
        try (var f = new Fixture("")) {
            Object session = f.active();
            RelayEgressGate.shared.disableAndDrain(1000);
            RelayEgressGate.shared.enableAfterRestore();
            StandaloneWebSocket.attempts = 0;
            StandaloneWebSocket.next = (target, bearer) -> {
                android.os.SystemClock.now = StandaloneWebSocket.attempts == 1 ? 0 : 60_000;
                throw new RelayHTTPException(401, "fixture expired");
            };
            ((Runnable) session).run();
            check(StandaloneWebSocket.attempts == 0, "old media task revived after pure-local exit");
        }
    }

    private static void callCanCompleteBeforeSessionCreation() throws Exception {
        var observation = CallRepository.observeOutgoing("5550100");
        var call = new android.telecom.Call(1, 1, "5550100");
        String id = CallRepository.add(call);
        CallRepository.remove(call);
        try (var f = new Fixture("")) {
            set(f.manager, "sessions", new QueuedExecutor());
            var descriptor = new JSONObject().put("call_id", "early-call")
                    .put("call_uuid", "22222222-2222-4222-8222-222222222222")
                    .put("call_secret", MEDIA_SECRET).put("relay_url", "https://example.invalid");
            f.manager.startOutgoing(descriptor, observation);
            f.manager.handleCallEvent(registration(), event("previous-call", "outgoing", "ended"), f.relay);
            check(f.active() != null && f.relay.states.isEmpty(), "old event cannot end early-completed owner");
            f.manager.handleCallEvent(registration(), event(id, "outgoing", "ended"), f.relay);
            check(f.active() == null && f.relay.states.size() == 1, "call completed before session creation must still release");
            check("early-call".equals(f.relay.states.get(0).optString("call_id")), "notify correct early-call identity");
        } finally { observation.close(); }
    }

    private static void endedBeforeEventDrainStillReleasesOutgoing() throws Exception {
        try (var f = new Fixture("")) {
            set(f.descriptor, "outgoingObservation", CallRepository.observeOutgoing("5550100"));
            var call = new android.telecom.Call(1, 1, "5550100");
            String id = CallRepository.add(call);
            call.setStateForTest(android.telecom.Call.STATE_DISCONNECTED);
            CallRepository.remove(call);
            f.manager.handleCallEvent(registration(), event(id, "outgoing", "dialing"), f.relay);
            f.manager.handleCallEvent(registration(), event(id, "outgoing", "ended"), f.relay);
            check(f.relay.states.size() == 2 && f.active() == null,
                    "outgoing that ended before queue drain must still notify and release its own cloud session");
        }
    }

    private static final String MEDIA_SECRET = "synthetic-media-secret-0123456789";

    private static void invalidMediaNeverOpensSocket() throws Exception {
        check(!VoiceKeyStore.validMediaSecret(MEDIA_SECRET + "\r\n") && !VoiceKeyStore.validMediaSecret("too-short"),
                "reject malformed media credentials");
        for (String relay : new String[]{"https://other.invalid", "https://example.invalid:8443",
                "https://example.invalid?token=old", "https://user@example.invalid"}) {
            try (var f = new Fixture("owner")) {
                StandaloneWebSocket.next = (target, bearer) -> { throw new AssertionError("off-origin media"); };
                set(f.descriptor, "relayURL", relay);
                ((Runnable) f.active()).run();
            } finally { StandaloneWebSocket.next = null; }
        }
    }

    private static void media401RetriesThenStopsWithoutReplacingLiveSlot() throws Exception {
        var call = new android.telecom.Call(4);
        String id = CallRepository.add(call);
        try (var f = new Fixture(id)) {
            Object session = f.active();
            StandaloneWebSocket.attempts = 0;
            StandaloneWebSocket.next = (target, bearer) -> {
                check(target.toString().equals("wss://example.invalid/v1/calls/11111111-1111-4111-8111-111111111111/connect?role=agent")
                        && MEDIA_SECRET.equals(bearer), "initial and retry must use only the media Bearer");
                android.os.SystemClock.now = StandaloneWebSocket.attempts == 1 ? 0 : 60_000;
                throw new RelayHTTPException(401, "call authentication failed");
            };
            ((Runnable) session).run();
            check(StandaloneWebSocket.attempts == 2, "401 must retry, then stop at budget");
            check(f.active() == session && !(boolean)field(session, "running"), "exhaustion must retain live slot but stop media");
            f.manager.abandonCallEvent(event(id, "incoming", "ended").toString());
            check(f.active() == null, "ended must release stopped session");
        } finally { CallRepository.remove(call); StandaloneWebSocket.next = null; }
    }

    private static void successfulHandshakeResetsMedia401Window() throws Exception {
        try (var f = new Fixture("owner")) {
            Object session = f.active();
            StandaloneWebSocket.attempts = 0;
            var socket = new StandaloneWebSocket(() -> {
                set(session, "running", false);
                throw new java.io.IOException("test read complete");
            });
            StandaloneWebSocket.next = (target, bearer) -> {
                if (StandaloneWebSocket.attempts == 1) {
                    android.os.SystemClock.now = 0;
                    throw new RelayHTTPException(401, "call authentication failed");
                }
                return socket;
            };
            ((Runnable)session).run();
            check(StandaloneWebSocket.attempts == 2 && socket.closed, "temporary 401 must recover and clean socket");
            var retry = (CloudCallRetryPolicy.MediaRetry)field(session, "mediaRetry");
            check(retry.outcome(new RelayHTTPException(401, ""), 4, 120_000) == CloudCallRetryPolicy.MediaOutcome.RECONNECT,
                    "real successful handshake must reset unauthorized history");
        } finally { StandaloneWebSocket.next = null; }
    }

    private static void pendingDialBindsOnlyUniqueNewMatchingCall() throws Exception {
        var old = new android.telecom.Call(4, 1, "5550100");
        String oldID = CallRepository.add(old);
        var observation = CallRepository.observeOutgoing("5550100");
        var other = new android.telecom.Call(1, 1, "5550199");
        String otherID = CallRepository.add(other);
        var created = new android.telecom.Call(1, 1, "5550100");
        String createdID = CallRepository.add(created);
        try (var f = new Fixture("")) {
            set(f.descriptor, "outgoingObservation", observation);
            f.manager.handleCallEvent(registration(), event(oldID, "outgoing", "ended"), f.relay);
            check(createdID.equals(f.boundID()) && f.relay.states.isEmpty(), "bind only newly created matching call, ignore old end");
            f.manager.handleCallEvent(registration(), event(otherID, "outgoing", "active"), f.relay);
            check(f.relay.states.isEmpty(), "different-number call cannot drive session");
            f.manager.handleCallEvent(registration(), event(createdID, "outgoing", "dialing"), f.relay);
            check(f.relay.states.size() == 1 && "connecting".equals(f.relay.states.get(0).optString("phase")), "owned call must connect");
            CallRepository.remove(created);
            f.manager.handleCallEvent(registration(), event(createdID, "outgoing", "ended"), f.relay);
            check(f.active() == null, "bound call must close even after Telecom removes it");
        } finally {
            observation.close(); CallRepository.remove(old); CallRepository.remove(other); CallRepository.remove(created);
        }
    }

    private static void cachedDialCannotRecreateEndedSession() throws Exception {
        var context = new android.content.Context();
        context.setSystemService(android.app.role.RoleManager.class, new android.app.role.RoleManager());
        var created = new android.telecom.Call(1, 1, "5550100");
        var telecom = new android.telecom.TelecomManager() {
            @Override public void placeCall(android.net.Uri number, android.os.Bundle extras) {
                super.placeCall(number, extras); CallRepository.add(created);
            }
        };
        context.setSystemService(android.telecom.TelecomManager.class, telecom);
        var ctor = StandaloneAgentGateway.class.getDeclaredConstructor(android.content.Context.class);
        ctor.setAccessible(true);
        var gateway = ctor.newInstance(context);
        Field singleton = StandaloneCloudMediaManager.class.getDeclaredField("instance"); singleton.setAccessible(true);
        Object previous = singleton.get(null);
        try (var f = new Fixture("")) {
            var executor = new QueuedExecutor();
            set(f.manager, "sessions", executor);
            singleton.set(null, f.manager);
            VoiceFixture.trust(context);
            var call = new JSONObject().put("call_id", "outgoing-33333333-3333-4333-8333-333333333333")
                    .put("generation", 1).put("direction", "outgoing").put("call_uuid", "22222222-2222-4222-8222-222222222222")
                    .put("call_secret", MEDIA_SECRET).put("relay_url", "https://example.invalid");
            var command = new JSONObject().put("command_id", "33333333-3333-4333-8333-333333333333")
                    .put("type", "dial").put("number", "5550100").put("call", call);
            RelayEgressGate.shared.disableAndDrain(1000);
            var denied = gateway.executeCloudCommand(command);
            check("failed".equals(denied.optString("status")) && telecom.dialCount == 0 && executor.tasks == 0,
                    "late cloud command must not dial or create media in pure local");
            RelayEgressGate.shared.enableAfterRestore();
            check("failed".equals(gateway.executeCloudCommand(command).optString("status")) && telecom.dialCount == 0,
                    "unsigned dial must be refused");
            VoiceFixture.signDial(command);
            var first = gateway.executeCloudCommand(command);
            check("completed".equals(first.optString("status")), "synthetic dial must succeed: " + first);
            check(executor.tasks == 1, "successful dial must schedule media once");
            check(CallRepository.id(created).equals(field(field(f.active(), "descriptor"), "androidID")), "dial must capture actual new Telecom call");
            f.manager.close();
            var replay = gateway.executeCloudCommand(command);
            check("completed".equals(replay.optString("status")) && telecom.dialCount == 1, "cached dial must not redial");
            check(executor.tasks == 1 && f.active() == null, "cached dial must not resurrect media");
            check(!VoiceKeyStore.reserveDial(context.reopen(), command), "dial replay survived process restart");
        } finally { singleton.set(null, previous); CallRepository.remove(created); }
    }

    static final class QueuedExecutor extends java.util.concurrent.AbstractExecutorService {
        int tasks;
        public void execute(Runnable command) { tasks++; }
        public void shutdown() {}
        public java.util.List<Runnable> shutdownNow() { return java.util.List.of(); }
        public boolean isShutdown() { return false; }
        public boolean isTerminated() { return false; }
        public boolean awaitTermination(long time, java.util.concurrent.TimeUnit unit) { return true; }
    }

    private static void lateOutgoingCannotBindUnownedSession(String state) throws Exception {
        try (var f = new Fixture("")) {
            f.manager.handleCallEvent(registration(), event("previous-call", "outgoing", state), f.relay);
            check(f.relay.states.isEmpty(), "late " + state + " must not be submitted as new call");
            check(f.active() != null, "late " + state + " must not close new call");
            check(f.boundID().isEmpty(), "late " + state + " must not bind old Telecom ID");
        }
    }

    private static void otherCallCannotEndOwnedSession() throws Exception {
        try (var f = new Fixture("owner")) {
            f.manager.handleCallEvent(registration(), event("waiting", "incoming", "ended"), f.relay);
            check(f.relay.states.isEmpty() && f.active() != null, "waiting call cannot affect owner");
        }
    }

    private static void ownEndedClosesSession() throws Exception {
        try (var f = new Fixture("owner")) {
            f.manager.handleCallEvent(registration(), event("owner", "outgoing", "ended"), f.relay);
            check(f.active() == null && f.relay.states.size() == 1, "owner ended must close and notify");
            check("new-cloud-call".equals(f.relay.states.get(0).optString("call_id")), "Relay identity must stay fixed");
        }
    }

    private static void droppedEndedClosesOnlyOwner() throws Exception {
        try (var f = new Fixture("owner")) {
            f.manager.abandonCallEvent(event("other", "incoming", "ended").toString());
            check(f.active() != null, "dropping another call cannot close owner");
            f.manager.abandonCallEvent(event("owner", "incoming", "ended").toString());
            check(f.active() == null, "dropping owner's end must release it");
            check(f.relay.states.isEmpty(), "abandon must never send another HTTP request");
        }
    }

    static JSONObject event(String id, String direction, String state) throws Exception {
        return new JSONObject().put("call_id", id).put("direction", direction).put("state", state);
    }
    static JSONObject registration() throws Exception {
        return new JSONObject().put("device_id", "test-device").put("android_agent_id", "test-agent")
                .put("device_secret", "synthetic-secret");
    }
    static void check(boolean condition, String message) { if (!condition) throw new AssertionError(message); }
    static Object field(Object object, String name) throws Exception {
        Field field = object.getClass().getDeclaredField(name); field.setAccessible(true); return field.get(object);
    }
    static void set(Object object, String name, Object value) throws Exception {
        Field field = object.getClass().getDeclaredField(name); field.setAccessible(true); field.set(object, value);
    }

    static final class Fixture implements AutoCloseable {
        final StandaloneCloudMediaManager manager;
        final Object descriptor;
        final StandaloneRelayClient relay = new StandaloneRelayClient();
        Fixture(String androidID) throws Exception {
            var constructor = StandaloneCloudMediaManager.class.getDeclaredConstructor(android.content.Context.class);
            constructor.setAccessible(true);
            var context = new android.content.Context();
            VoiceFixture.trust(context);
            manager = constructor.newInstance(context);
            set(manager, "answers", (java.util.concurrent.Executor) Runnable::run);
            var type = Class.forName("com.airsim.phonecontrol.StandaloneCloudMediaManager$Descriptor");
            var descriptorConstructor = type.getDeclaredConstructors()[0]; descriptorConstructor.setAccessible(true);
            descriptor = descriptorConstructor.newInstance("new-cloud-call", "11111111-1111-4111-8111-111111111111", 1L,
                    MEDIA_SECRET, "https://example.invalid", "outgoing", androidID);
            var sessionType = Class.forName("com.airsim.phonecontrol.StandaloneCloudMediaManager$CloudSession");
            var sessionConstructor = sessionType.getDeclaredConstructor(StandaloneCloudMediaManager.class, type); sessionConstructor.setAccessible(true);
            set(manager, "active", sessionConstructor.newInstance(manager, descriptor));
        }
        Object active() throws Exception { return field(manager, "active"); }
        String boundID() throws Exception { return (String)field(descriptor, "androidID"); }
        public void close() { manager.close(); }
    }
}
