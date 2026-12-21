package com.airsim.phonecontrol;

import android.os.Bundle;

/** The Personal overlay seals the editor's saved-instance state. */
final class HostScreen {
    static Bundle restore(Bundle state, String purpose) { return state; }
    static void save(Bundle state, Bundle target, String purpose) { target.putAll(state); }
}
