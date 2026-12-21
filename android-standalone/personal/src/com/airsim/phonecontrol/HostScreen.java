package com.airsim.phonecontrol;

import android.os.Bundle;
import java.io.File;
import java.util.HashMap;

/** Only app-owned strings pass through this boundary. Never unmarshal an external Parcel. */
final class HostScreen {
    static Bundle restore(Bundle state, String purpose) {
        if (state == null || !state.containsKey("local_state_v1")) return state; // pre-upgrade
        var vault = HostPreferences.vault();
        return vault.locked(() -> {
            var values = HostPreferences.decode(vault.open(state.getByteArray("local_state_v1"), new File(purpose)));
            Bundle result = new Bundle();
            for (var field : values.entrySet()) result.putString(field.getKey(), (String) field.getValue());
            return result;
        });
    }

    static void save(Bundle state, Bundle target, String purpose) {
        var vault = HostPreferences.vault();
        target.putByteArray("local_state_v1", vault.locked(() -> {
            var values = new HashMap<String, Object>();
            for (String key : state.keySet()) {
                String value = state.getString(key);
                if (value != null) values.put(key, value);
            }
            return vault.seal(new File(purpose), HostPreferences.encode(values));
        }));
    }
}
