package com.airsim.phonecontrol;

import java.nio.ByteBuffer;
import java.security.GeneralSecurityException;
import java.util.Arrays;

/** Three fixed-size slots (LAN, alternate LAN, VPN). Only DNS-SD service metadata
 * and random ciphertext are public. A discovery result is never a live identity. */
final class LanDiscovery {
    private static final String DOMAIN = "AirSIM/lan/discovery/1";

    static String announce(byte[] root, VoWLANGatewaySet.Announcement routes) throws GeneralSecurityException {
        ByteBuffer bytes = ByteBuffer.allocate(24);
        put(bytes, routes.primary());
        put(bytes, routes.lan());
        put(bytes, routes.overlay());
        byte[] key = PairingCrypto.decodeBase64URL(VoWLANAuth.sign(root, DOMAIN));
        try { return PairingCrypto.base64URL(PairingCrypto.seal(bytes.array(), key, DOMAIN)); }
        finally { Arrays.fill(key, (byte)0); }
    }

    private static void put(ByteBuffer bytes, VoWLANGatewaySet.Endpoint route) {
        if (route == null) { bytes.putLong(0); return; }
        for (String octet : route.host().split("\\.")) bytes.put((byte)Integer.parseInt(octet));
        bytes.putShort((short)route.controlPort()).putShort((short)route.pcmPort());
    }
}
