package com.airsim.phonecontrol;

import android.content.Context;
import java.io.IOException;
import java.util.Arrays;

/** Select an existing local credential by a per-connection proof, never by an advertised ID. */
final class LanGateway {
    static byte[] companionKey(byte[] root, String androidID) {
        return PairingCrypto.decodeBase64URL(VoWLANAuth.sign(root, "AirSIM/watch-handoff/1/" + androidID));
    }

    static LanSession authenticate(Context context, byte[] hello, boolean media) throws Exception {
        long now = System.currentTimeMillis()/1000;
        for (var record : VoWLANPairingStore.records(context)) {
            String owner = record.id();
            java.util.function.BooleanSupplier paired = () -> VoWLANPairingStore.isPaired(context, owner);
            byte[] root = record.secretCopy();
            byte[] watch = null;
            try {
                LanSession session = LanSession.accept(hello, root, owner,
                        media ? LanSession.MEDIA : LanSession.CONTROL, paired);
                if (session != null) return session;
                watch = WatchMediaGrant.controlKey(root);
                if (!media) {
                    session = LanSession.accept(hello, watch, owner, LanSession.WATCH, paired);
                    if (session != null) return session;
                } else {
                    for (String id : CallRepository.callIDs()) {
                        if (!CallRepository.permitsPCM(id)) continue;
                        byte[] key = companionKey(root, id);
                        try {
                            session = LanSession.accept(hello, key, owner, "companion", paired);
                            if (session != null) {
                                session.companionCall = id;
                                return session;
                            }
                        } finally { Arrays.fill(key, (byte)0); }
                    }
                    for (String grant : WatchMediaSessions.attaching(owner, now)) {
                        byte[] key = WatchMediaGrant.mediaKey(watch, grant);
                        try {
                            session = LanSession.accept(hello, key, owner, LanSession.GRANT, paired);
                            if (session != null) return session;
                        } finally { Arrays.fill(key, (byte)0); }
                    }
                }
            } finally {
                Arrays.fill(root, (byte)0);
                if (watch != null) Arrays.fill(watch, (byte)0);
            }
        }
        throw new IOException("unknown LAN peer");
    }
}
