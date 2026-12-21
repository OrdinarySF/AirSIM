package com.airsim.phonecontrol;

import java.util.ArrayList;
import java.util.List;
import java.util.Set;

import static com.airsim.phonecontrol.SMSPushStatus.*;

/** Synthetic Relay replies, real retry ordering, no network or device. */
public final class CloudSMSDeliveryTests {
    private static StandaloneRelayClient.Response reply(int status, String body) {
        return new StandaloneRelayClient.Response(status, body, 0);
    }

    public static void main(String[] args) throws Exception {
        var gate = new RelayEgressGate(false);
        var delivery = new CloudSMSDelivery(7, gate.generation());
        var uploader = new CloudSMSUploader(() -> 0);
        var settled = new ArrayList<String>();
        CloudSMSUploader.Listener quiet = (error, verdict, attempts, pause) -> {};
        var failed = reply(502, "{\"error\": \"APNs delivery failed\"}\n");
        var accepted = reply(202, "{\"pushed\":true}");
        assert delivery.status(7) == UNKNOWN;
        uploader.flush(List.of("a"), delivery.observe(Set.of("a"), id -> failed),
                settled::add, quiet, () -> 0, () -> true, true);
        assert delivery.status(7) == PUSH_FAILED && settled.isEmpty();
        assert delivery.receipt().isEmpty();
        assert delivery.status(8) == UNKNOWN : "old pairing failure leaked";
        uploader.flush(List.of("a"), delivery.observe(Set.of("a"), id -> accepted),
                settled::add, quiet, () -> 14_999, () -> true, true);
        assert delivery.status(7) == PUSH_FAILED && settled.isEmpty() : "cooldown lost";
        uploader.flush(List.of("a", "b"), delivery.observe(Set.of("a", "b"), id -> {
            if (id.equals("a")) {
                assert settled.equals(List.of("b"));
                assert delivery.status(7) == PUSH_FAILED : "unrelated receipt cleared retry";
            }
            return accepted;
        }), settled::add, quiet, () -> 15_000, () -> true, true);
        assert settled.equals(List.of("b", "a")) && delivery.status(7) == RECOVERED;
        assert delivery.receipt().equals("pushed");
        assert delivery.status(8) == UNKNOWN : "old pairing success leaked";

        for (var unclear : List.of(reply(200, "{\"ok\":true}"), reply(202, "{}"),
                reply(202, "{\"pushed\":\"true\"}"), reply(200, "{\"pushed\":true}"),
                reply(202, "{\"pushed\":true,\"duplicate\":true}"),
                reply(502, "<html>Bad Gateway</html>"), reply(503, "{\"error\":\"APNs delivery failed\"}"),
                reply(502, "{\"error\":\"untrusted arbitrary proxy detail\"}"))) {
            var retry = new CloudSMSUploader(() -> 0);
            retry.flush(List.of("c"), delivery.observe(Set.of("c"), id -> unclear),
                    id -> { throw new AssertionError("unclear response settled"); },
                    quiet, () -> 0, () -> true, true);
            assert delivery.status(7) == RETRYING;
            assert delivery.receipt().isEmpty();
            retry.flush(List.of("c"), delivery.observe(Set.of("c"), id -> reply(202, "{\"duplicate\":true}")),
                    settled::add, quiet, () -> 30_000, () -> true, true);
            assert delivery.status(7) == DUPLICATE : "duplicate is not a fresh push";
            assert delivery.receipt().equals("duplicate");
        }
        uploader.flush(List.of("bad"), delivery.observe(Set.of("bad"),
                id -> reply(400, "{\"error\":\"invalid encrypted SMS\"}")),
                new CloudSMSUploader.Ledger() {
                    public void settled(String id) { throw new AssertionError("rejection is not delivery"); }
                    public void rejected(String id) { settled.add("rejected"); }
                }, quiet, () -> 31_000, () -> true, true);
        assert delivery.status(7) == REJECTED && settled.contains("rejected");
        new CloudSMSUploader(() -> 0).flush(List.of("d"), delivery.observe(Set.of("d"), id -> failed),
                settled::add, quiet, () -> 0, () -> true, true);
        assert delivery.status(7) == PUSH_FAILED;
        delivery.observe(Set.of(), id -> accepted);
        assert delivery.status(7) == UNKNOWN : "eviction is not a successful retry";
        delivery.observe(Set.of("fresh"), id -> accepted).send("fresh");
        assert delivery.status(7) == ACCEPTED;
        assert gate.disableAndDrain(0);
        gate.enableAfterRestore();
        assert delivery.status(7) == UNKNOWN : "old push survived off/on";
        System.out.println("CloudSMSDeliveryTests passed");
    }
}
