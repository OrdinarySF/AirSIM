package com.airsim.phonecontrol;

import java.security.GeneralSecurityException;
import java.security.MessageDigest;
import java.time.Instant;
import java.util.Base64;
import java.util.UUID;
import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;
import static java.nio.charset.StandardCharsets.UTF_8;

/** One-shot routing authority only. Never derives a message key. */
final class RelayProof {
    private final SecretKeySpec verifier;
    private final String stamp;
    private final String proof;

    RelayProof(String credential, String method, String path, String body) throws GeneralSecurityException {
        if (credential.isBlank()) throw new GeneralSecurityException();
        if (credential.startsWith("ar1.")) {
            byte[] scoped = Base64.getUrlDecoder().decode(credential.substring(4));
            if (scoped.length != 32) throw new GeneralSecurityException();
            verifier = new SecretKeySpec(scoped,"HmacSHA256");
        } else {
            // Upgrade in place from the original registration. Never put the bearer on the wire.
            Mac role = Mac.getInstance("HmacSHA256");
            role.init(new SecretKeySpec(MessageDigest.getInstance("SHA-256").digest(credential.getBytes(UTF_8)), "HmacSHA256"));
            verifier = new SecretKeySpec(role.doFinal("AirSIM/Role/v1\nagent".getBytes(UTF_8)),"HmacSHA256");
        }
        stamp = Instant.now().getEpochSecond() + "." + UUID.randomUUID();
        proof = sign("AirSIM/Request/v1\n"+method+"\n"+path+"\n"+stamp+"\n"+body);
    }

    private String sign(String input) throws GeneralSecurityException {
        Mac mac = Mac.getInstance("HmacSHA256");
        mac.init(verifier);
        return Base64.getUrlEncoder().withoutPadding().encodeToString(mac.doFinal(input.getBytes(UTF_8)));
    }

    String token() { return stamp + "." + proof; }

    void verify(String header, int status, String data) throws GeneralSecurityException {
        String expected = sign("AirSIM/Response/v1\n"+proof+"\n"+status+"\n"+data);
        if (header == null || !MessageDigest.isEqual(expected.getBytes(UTF_8),header.getBytes(UTF_8)))
            throw new GeneralSecurityException("relay_response_unverified");
    }
}