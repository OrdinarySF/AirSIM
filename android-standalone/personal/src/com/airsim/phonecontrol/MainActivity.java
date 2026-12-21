package com.airsim.phonecontrol;

import android.app.Activity;
import android.app.AlertDialog;
import android.content.Intent;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.provider.Settings;
import android.widget.Toast;
import java.util.ArrayDeque;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

import static com.airsim.phonecontrol.HostState.*;

/** Personal is the host. Telecom and the default SMS role own their system entry points. */
public final class MainActivity extends Activity {
    enum Page { HOME, PHONE, MESSAGES, DEVICE, AUDIO }
    interface Task { void run() throws Exception; }
    final Handler handler = new Handler(Looper.getMainLooper());
    private final ExecutorService worker = Executors.newSingleThreadExecutor();
    private final ArrayDeque<Page> history = new ArrayDeque<>();
    private final Runnable poll = this::refresh;
    private Page page = Page.HOME;
    private HostReader reader;
    private HostView ui;
    private HostPairing pairing;
    private HostState state;
    private boolean visible;
    private int revision;
    HostActions actions;

    @Override protected void onCreate(Bundle saved) {
        LocalPhoneUI.theme(this);
        super.onCreate(saved);
        if (!HostPreferences.ready()) {
            var retry = new android.widget.Button(this);
            retry.setText("本机加密数据暂不可用，请解锁后点按重试。请勿清除数据或降级。");
            retry.setOnClickListener(v -> {
                ((StandaloneBridgeApplication) getApplication()).startWithStorage();
                if (HostPreferences.ready()) recreate();
            });
            setContentView(retry);
            return;
        }
        actions = new HostActions(this);
        reader = new HostReader(this);
        ui = new HostView(this, actions::perform);
        setContentView(ui.scroll);
        if (saved != null) {
            page = Page.valueOf(saved.getString("page", "HOME"));
            if (page != Page.HOME) history.push(Page.HOME);
        }
        ui.header("AirSIM", null);
        ui.note("正在检查本机状态…");
        if (saved == null) handle(getIntent());
    }

    @Override protected void onNewIntent(Intent intent) {
        super.onNewIntent(intent);
        handle(intent);
    }

    private void handle(Intent intent) {
        if (intent == null || ui == null) return;
        String target = intent.getStringExtra("local_open_page");
        if ("MESSAGES".equals(target)) show(Page.MESSAGES);
        if (Intent.ACTION_DIAL.equals(intent.getAction()) || "CALLS".equals(target)) {
            var uri = intent.getData();
            actions.dial(uri != null && "tel".equals(uri.getScheme()) ? uri.getSchemeSpecificPart() : "");
        }
    }

    @Override protected void onSaveInstanceState(Bundle out) {
        super.onSaveInstanceState(out);
        out.putString("page", page.name());
    }

    @Override protected void onResume() {
        super.onResume();
        if (ui == null) return;
        visible = true;
        if (state != null) render();
        refresh();
    }

    @Override protected void onPause() {
        visible = false;
        revision++;
        handler.removeCallbacks(poll);
        super.onPause();
    }

    @Override protected void onStop() {
        if (pairing != null) back();
        super.onStop();
    }

    @Override protected void onDestroy() {
        if (pairing != null) pairing.close();
        worker.shutdownNow();
        handler.removeCallbacksAndMessages(null);
        super.onDestroy();
    }

    @Override public void onRequestPermissionsResult(int id, String[] permissions, int[] results) {
        super.onRequestPermissionsResult(id, permissions, results);
        SimSlotJson.startSignals(this);
        refresh();
    }

    void post(Runnable task) {
        handler.post(() -> { if (!isFinishing() && !isDestroyed()) task.run(); });
    }

    void message(String text) { Toast.makeText(this, text, Toast.LENGTH_LONG).show(); }
    void postMessage(String text) { post(() -> message(text)); }

    void work(Task action, String failure) {
        worker.execute(() -> {
            try { action.run(); }
            catch (Exception error) { postMessage(failure); }
            post(this::refresh);
        });
    }

    void refresh() {
        handler.removeCallbacks(poll);
        if (!visible || pairing != null) return;
        int ticket = ++revision;
        worker.execute(() -> {
            HostState sample;
            try { sample = reader.read(); }
            catch (Exception error) { sample = null; }
            HostState fresh = sample;
            post(() -> {
                if (!visible || pairing != null || revision != ticket) return;
                if (fresh == null || !fresh.equals(state)) {
                    state = fresh;
                    render();
                }
                handler.postDelayed(poll, fresh != null && !fresh.link().agent() ? 900 : 3500);
            });
        });
    }

    void show(Page destination) {
        if (page == destination) return;
        history.push(page);
        page = destination;
        if (state != null) render();
        ui.scroll.scrollTo(0, 0);
    }

    @Override public void onBackPressed() { back(); }
    void back() {
        if (pairing != null) {
            pairing.close();
            pairing = null;
            refresh();
        } else if (!history.isEmpty()) page = history.pop();
        else { finish(); return; }
        render();
        ui.scroll.scrollTo(0, 0);
    }

    void pair() {
        if (pairing != null) return;
        if (VoWLANGatewayService.busyForPairing()) { message("请在通话结束后配对"); return; }
        handler.removeCallbacks(poll);
        pairing = new HostPairing(this, ui);
        ui.scroll.scrollTo(0, 0);
    }

    void render() {
        if (pairing != null) return;
        if (state == null) {
            ui.header("AirSIM", null);
            ui.section("");
            ui.item("未能读取本机状态", "点按重新检查", this::refresh);
            return;
        }
        switch (page) {
            case HOME -> ui.overview(state, () -> show(Page.PHONE), () -> show(Page.MESSAGES));
            case PHONE -> phone();
            case MESSAGES -> messages();
            case DEVICE -> device();
            case AUDIO -> audio();
        }
    }

    private void phone() {
        ui.header("电话", this::back);
        ui.section("");
        ui.check("来电通知", state.calls());
        if (state.calls().ready()) ui.check("双向音频", state.audio());
        if (state.audio().ready()) ui.check("拨出电话", state.outgoing());
        if (!state.access().dialer() && state.calls().repair() != Action.DIALER)
            ui.button("设为默认电话", () -> actions.perform(Action.DIALER));
        if (!state.access().fullScreen()) ui.button("允许锁屏来电全屏显示", () -> actions.perform(Action.FULL_SCREEN));
        ui.section("线路与提醒");
        if (state.readable()) ui.item("通话卡", state.defaultLine(), actions::choose);
        ui.item("来电提醒", AppConfig.MODE_LOCAL_AND_PUSH.equals(AppConfig.mode(this))
                ? "同时提醒本机" : "本机静默", actions::mode);
        ui.item("通话音频", state.channel(), () -> show(Page.AUDIO));
        if (state.link().cloud() && state.audio().repair() != Action.VOICE) ui.button("云端通话指纹", actions::voice);
        ui.note("通话卡仅用于 AirSIM。Duo 指定线路时优先使用指定的卡。紧急呼叫请用系统电话。");
    }

    private void messages() {
        ui.header("短信", this::back);
        ui.section("");
        ui.check("接收与同步", state.messages());
        if (state.link().cloud())
            ui.newRow("", "云端推送", state.pushText(), "", state.pushProblem() ? ui.caution : ui.secondary, null);
        if (state.access().smsCapable()) ui.check("从 Duo 发送", state.sending());
        if (state.link().cloud() && !state.pushProblem() && state.link().smsPush() != SMSPushStatus.UNKNOWN)
            ui.note("Apple 接受推送后，请在 Duo 上确认是否收到并解密。");
        ui.note("云端只转发加密的来信。发送短信时，请让 Duo 和本机在同一局域网直连。");
        ui.section("收信不全时");
        ui.item("默认短信应用", state.access().smsRole() ? "已设为 AirSIM" : "可选，由 AirSIM 接管短信和彩信",
                () -> actions.perform(Action.DEFAULT_SMS));
        if (!state.access().receive() && state.messages().repair() != Action.RECEIVE)
            ui.button("允许接收短信", () -> actions.perform(Action.RECEIVE));
        if (!state.access().read()) ui.item("补收新短信", "允许读取短信，补收系统漏报的新消息",
                () -> actions.perform(Action.READ));
        if (xiaomi()) {
            ui.item("小米短信通知", SmsNotificationListenerService.isEnabled(this) ? "已授权" : "可选，仅补收小米短信通知",
                    () -> actions.open(new Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)));
            ui.section("发送时出现系统确认");
            ui.item("短信辅助操控", SmsConfirmationAccessibilityService.isEnabled(this) ? "已开启" : "仅在 AirSIM 发信时确认小米弹窗",
                    () -> actions.open(new Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)));
        }
    }

    private boolean xiaomi() {
        return "Xiaomi".equalsIgnoreCase(Build.MANUFACTURER) || "Redmi".equalsIgnoreCase(Build.BRAND);
    }

    private void device() {
        ui.header("设备", this::back);
        var link = state.link();
        ui.section("");
        ui.item("Duo", link.description(), null);
        if (link.paired()) {
            if (link.cloud()) ui.item("私有云", !link.internet() ? "网络不可用" : !link.relay() ? "等待心跳" :
                    link.commands() ? "心跳和命令通道正常" : "命令通道正在重连", null);
            ui.item("局域网", link.direct() ? "刚收到已配对设备的请求" :
                    link.listener() ? "等待设备连接" : "未连接", null);
            ui.button("重新连接", () -> actions.perform(Action.RECONNECT));
            ui.note("云端连接仅表示本机已连到中继，无法确认 Duo 是否在线。");
            if (link.cloud() && (!state.security().callPush() || !state.security().smsPush()))
                ui.note("请在 Duo 开启通知，打开 AirSIM 后重新连接。");
        }
        ui.section("配对与安全");
        if (link.cloud()) {
            ui.item("通话指纹", switch (state.security().voice()) {
                case TRUSTED -> "本机已确认";
                case PENDING -> "等待核对";
                case ABSENT -> "密钥不可用";
            }, actions::voice);
            ui.item("短信加密", state.security().smsKey() ? "密钥已就绪" : "请解锁后重试，缺少密钥时需重新配对", null);
        }
        ui.button(link.paired() ? "重新配对" : "配对 Duo", () -> {
            if (!link.paired()) pair();
            else new AlertDialog.Builder(this).setTitle("重新配对？")
                    .setMessage("完成新配对会更新连接和密钥。网络暂时中断时，先尝试重新连接。")
                    .setNegativeButton("取消", null).setPositiveButton("继续", (d, i) -> pair()).show();
        });
        ui.section("本机");
        ui.item("后台运行", "允许自启动，并将电池用量设为无限制", () -> actions.perform(Action.APP));
        ui.button("局域网与端口", actions::network);
        ui.item("应用权限", "管理电话、短信和通知", () -> actions.perform(Action.APP));
        ui.note(Build.MODEL + " · AirSIM " + AppInformation.version(this));
    }

    private void audio() {
        ui.header("通话音频", this::back);
        var bridge = ShizukuBridgeManager.get(this);
        var channel = PrivilegeChannelPreference.get(this);
        ui.section("");
        ui.item("通话音频", state.access().audio() ? state.channel() + " 已就绪" : "等待授权或启动", null);
        ui.item("授权方式", PrivilegeChannelPreference.label(channel), actions::channel);
        if (!state.access().audio()) {
            var launch = getPackageManager().getLaunchIntentForPackage(ShizukuBridgeManager.MANAGER_PACKAGE);
            if (channel != PrivilegeChannelPreference.Channel.ROOT && launch != null) {
                ui.button("打开 Shizuku", () -> actions.open(launch));
                ui.button("授权并启动", () -> {
                    bridge.requestPermission();
                    message("请确认 Shizuku 已启动，并允许 AirSIM 使用");
                });
            }
            if (channel != PrivilegeChannelPreference.Channel.SHIZUKU)
                ui.button("请求 Root 授权", bridge::requestRootPermission);
            if (channel != PrivilegeChannelPreference.Channel.ROOT && launch == null)
                ui.note("未安装 Shizuku。未取得 Root 权限的手机请先安装并启动 Shizuku。");
        }
        ui.section("本机声音");
        ui.button("远程通话音量", actions::volume);
        ui.note("音频桥启动后仍需实际通话确认双方能听到声音。降低本机音量可能影响 Duo 的收音。");
    }
}
