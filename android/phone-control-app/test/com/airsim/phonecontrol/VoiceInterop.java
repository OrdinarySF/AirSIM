package com.airsim.phonecontrol;

import org.json.JSONObject;

import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.security.SecureRandom;
import java.time.Instant;

import static java.nio.charset.StandardCharsets.UTF_8;

/** Synthetic data only. The test driver is never packaged in the APK. */
public final class VoiceInterop {
    public static void main(String[] args) throws Exception {
        BufferedReader input = new BufferedReader(new InputStreamReader(System.in, UTF_8));
        VoiceSession session = null;
        VoiceSession.Binding binding = null;
        for (String line; (line = input.readLine()) != null;) {
            try {
                JSONObject request = new JSONObject(line);
                JSONObject response = new JSONObject();
                if (request.has("root")) {
                    if (session != null) session.close();
                    binding = new VoiceSession.Binding(request.getString("device_id"), request.getString("agent_id"),
                            PairingCrypto.decodeBase64URL(request.getString("root")));
                    session = new VoiceSession(binding, request.getString("call_id"), request.getString("call_uuid"),
                            request.getLong("generation"), request.getString("direction"), new SecureRandom());
                    response.put("status", "ready");
                } else if (request.has("dial")) {
                    binding.verifyDial(request.getJSONObject("dial"), Instant.now().getEpochSecond());
                    response.put("status", "verified");
                } else if ("voice_hello".equals(request.optString("action"))) {
                    response = session.challenge(request);
                } else if (request.has("seal")) {
                    response.put("wire", PairingCrypto.base64URL(session.seal(PairingCrypto.decodeBase64URL(request.getString("seal")))));
                } else if (request.has("open")) {
                    response.put("pcm", PairingCrypto.base64URL(session.open(PairingCrypto.decodeBase64URL(request.getString("open")))));
                } else if (request.optBoolean("active")) {
                    response = session.active();
                } else {
                    session.verifyAnswer(request);
                    response = session.acknowledge();
                }
                System.out.println(response);
            } catch (Exception invalid) {
                System.out.println("{\"status\":\"voice_error\"}");
            }
        }
        if (session != null) session.close();
    }
}
