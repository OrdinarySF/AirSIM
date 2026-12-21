package com.airsim.phonecontrol;

import android.os.CountDownTimer;
import android.view.WindowManager;
import android.widget.TextView;

/** A code belongs to exactly one visible pairing window. Late callbacks cannot reopen it. */
final class HostPairing implements PairingServer.Listener {
    private final MainActivity activity;
    private final PairingServer server;
    private final TextView code, time, address;
    private CountDownTimer timer;
    private boolean closed;

    HostPairing(MainActivity activity, HostView ui) {
        this.activity = activity;
        activity.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
        ui.header("配对 Duo", activity::back);
        ui.note("让两台设备连接同一 Wi-Fi 或手机热点。在 Duo 的「设备」中点「添加设备」，选择这台手机并输入配对码。");
        ui.section("一次性配对码");
        code = ui.centered("正在生成…", 23);
        ui.note("两端都需更新。输入以下两行共 26 位，忽略空格。请勿截图或转发。");
        time = ui.centered("", 15);
        ui.section("找不到主机时，手动填写地址");
        address = ui.centered("", 15);
        ui.section("");
        ui.button("取消配对", activity::back);
        server = new PairingServer(activity, this);
        server.start();
        activity.handler.postDelayed(() -> {
            if (!closed && timer == null) onFailed("");
        }, 10_000);
    }

    public void onStarted(String value, String hosts, long expiresAt) {
        activity.handler.post(() -> {
            if (closed) return;
            code.setText(value.substring(0, 4) + " " + value.substring(4, 8) + " " + value.substring(8, 13)
                    + "\n" + value.substring(13, 17) + " " + value.substring(17, 21) + " " + value.substring(21));
            address.setText(hosts);
            timer = new CountDownTimer(Math.max(0, expiresAt - System.currentTimeMillis()), 1000) {
                public void onTick(long left) { time.setText((left + 999) / 1000 + " 秒后失效"); }
                public void onFinish() { onFailed("已过期"); }
            }.start();
        });
    }

    public void onSaved(boolean local, boolean smsKey, boolean listening) {
        activity.handler.post(() -> {
            if (closed) return;
            activity.back();
            activity.message(local ? "已保存局域网配对，请在 Duo 确认" :
                    smsKey ? "已保存配对，请在两端核对通话指纹" : "已配对，短信加密密钥未就绪");
            if (!local) activity.actions.voice();
        });
    }

    public void onFailed(String reason) {
        activity.handler.post(() -> {
            if (closed) return;
            activity.back();
            if (reason.contains("密钥已保存")) activity.message("密钥已保存，直连未就绪。请检查默认电话和音频权限");
            else if (reason.contains("过期")) activity.message("配对码已过期，请重新打开配对");
            else if (reason.contains("通话")) activity.message("请在通话结束后配对");
            else activity.message("无法配对，请检查局域网与端口后重试");
        });
    }

    void close() {
        closed = true;
        code.setText("");
        if (timer != null) timer.cancel();
        try { server.close(); } catch (Exception ignored) {}
        activity.getWindow().clearFlags(WindowManager.LayoutParams.FLAG_SECURE);
    }
}
