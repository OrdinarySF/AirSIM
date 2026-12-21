package com.airsim.phonecontrol;

import android.Manifest.permission;
import android.app.AlertDialog;
import android.app.role.RoleManager;
import android.content.Intent;
import android.content.pm.PackageManager;
import android.net.Uri;
import android.os.Build;
import android.provider.Settings;
import android.telecom.TelecomManager;
import android.telephony.TelephonyManager;
import android.text.InputType;
import android.view.WindowManager;
import android.widget.EditText;
import android.widget.LinearLayout;
import android.widget.TextView;
import java.util.ArrayList;
import java.util.List;

import static com.airsim.phonecontrol.HostState.Action;

/** Explicit user actions only. A resume, a status refresh or a permission callback never places a call. */
final class HostActions {
    private final MainActivity host;
    private final Uri app;
    private final List<String> requested = new ArrayList<>();

    HostActions(MainActivity host) {
        this.host = host;
        app = Uri.parse("package:" + host.getPackageName());
    }

    void perform(Action action) {
        switch (action) {
            case PAIR -> host.pair();
            case DEVICE -> host.show(MainActivity.Page.DEVICE);
            case PHONE -> grant(permission.READ_PHONE_STATE, permission.READ_PHONE_NUMBERS, permission.CALL_PHONE);
            case DIALER -> {
                var roles = host.getSystemService(RoleManager.class);
                if (roles != null && roles.isRoleAvailable(RoleManager.ROLE_DIALER))
                    open(roles.createRequestRoleIntent(RoleManager.ROLE_DIALER));
                else host.message("系统不支持更改默认电话");
            }
            case NOTIFICATIONS -> {
                if (Build.VERSION.SDK_INT >= 33 && missing(permission.POST_NOTIFICATIONS))
                    grant(permission.POST_NOTIFICATIONS);
                else open(new Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
                        .putExtra(Settings.EXTRA_APP_PACKAGE, host.getPackageName()));
            }
            case FULL_SCREEN -> open(new Intent(Settings.ACTION_MANAGE_APP_USE_FULL_SCREEN_INTENT, app));
            case AUDIO -> host.show(MainActivity.Page.AUDIO);
            case VOICE -> voice();
            case DEFAULT_SMS -> {
                if (DefaultSMSRole.held(host)) open(new Intent(Settings.ACTION_MANAGE_DEFAULT_APPS_SETTINGS));
                else DefaultSMSRole.request(host);
            }
            case RECEIVE -> grant(permission.RECEIVE_SMS);
            case SEND -> grant(permission.SEND_SMS);
            case READ -> grant(permission.READ_SMS);
            case CHOOSE -> choose();
            case APP -> open(new Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, app));
            case NETWORK -> open(new Intent(Settings.Panel.ACTION_INTERNET_CONNECTIVITY));
            case SIM_SETTINGS -> open(new Intent(Settings.ACTION_WIRELESS_SETTINGS));
            case RECONNECT -> reconnect();
            case NONE -> { }
        }
    }

    void open(Intent intent) {
        try { host.startActivity(intent); }
        catch (RuntimeException unavailable) {
            try { host.startActivity(new Intent(Settings.ACTION_SETTINGS)); }
            catch (RuntimeException denied) { host.message("请在系统设置中更改"); }
        }
    }

    private boolean missing(String name) {
        return host.checkSelfPermission(name) != PackageManager.PERMISSION_GRANTED;
    }

    void grant(String... permissions) {
        var need = new ArrayList<String>();
        for (String name : permissions) {
            if (!missing(name)) continue;
            if (requested.contains(name) && !host.shouldShowRequestPermissionRationale(name)) {
                perform(Action.APP);
                return;
            }
            need.add(name);
        }
        if (need.isEmpty()) { host.refresh(); return; }
        requested.addAll(need);
        host.requestPermissions(need.toArray(new String[0]), 31);
    }

    private void reconnect() {
        StandaloneAgentService.start(host);
        VoWLANGatewayService.start(host);
        host.message("正在检查连接");
        host.work(() -> {
            var store = new StandaloneAgentStore(host);
            if (store.cloudEnabled()) {
                StandaloneAgentService.sendManualHeartbeat();
                host.postMessage("云端已收到主机心跳");
            } else {
                host.postMessage("请让 Duo 与主机连接同一网络，再在 Duo 点「重新连接」");
            }
        }, "暂时无法连接，请检查网络。主机会自动重试");
    }

    private AlertDialog.Builder dialog(String title) {
        return new AlertDialog.Builder(host).setTitle(title).setNegativeButton("取消", null);
    }

    void choose() {
        host.work(() -> {
            var snapshot = DefaultCallAccount.snapshot(host);
            var accounts = snapshot.accounts();
            var choices = new ArrayList<String>();
            choices.add("跟随系统");
            int checked = DefaultCallAccount.selectedKey(host).isEmpty() ? 0 : -1;
            for (var account : accounts) {
                choices.add(HostReader.name(account) + "  " + account.carrierName());
                if (DefaultCallAccount.selectedKey(host).equals(account.key())) checked = choices.size() - 1;
            }
            int selection = checked;
            host.post(() -> dialog("默认通话卡")
                    .setSingleChoiceItems(choices.toArray(new String[0]), selection, (d, index) -> {
                        d.dismiss();
                        if (index == 0) {
                            DefaultCallAccount.followSystem(host);
                            host.refresh();
                        } else {
                            var selected = accounts.get(index - 1);
                            host.work(() -> {
                                for (var current : DefaultCallAccount.snapshot(host).accounts()) {
                                    if (current.key().equals(selected.key())) {
                                        DefaultCallAccount.select(host, current);
                                        return;
                                    }
                                }
                                host.postMessage("卡已变更，请重新选择");
                            }, "未能更改通话卡");
                        }
                    }).show());
        }, "未能读取 SIM 卡");
    }

    void voice() {
        host.work(() -> {
            var state = VoiceKeyStore.state(host);
            host.post(() -> {
                var builder = dialog(state.trusted() ? "本机已确认指纹" : "核对通话指纹")
                        .setMessage(state.fingerprint() + "\n\n两端指纹一致且都确认后，才能使用云端通话、短信和设备状态。指纹不同请勿确认。")
                        .setNeutralButton("移除指纹", (d, i) -> dialog("停用云端通话、短信和设备状态？")
                                .setMessage("可能中断当前通话。短信配对保留，恢复云端通话需要重新配对。")
                                .setPositiveButton("移除", (confirm, which) -> host.work(() -> {
                                    VoiceKeyStore.forget(host);
                                    host.postMessage("已移除通话指纹");
                                }, "未能移除指纹")).show());
                if (!state.trusted()) builder.setPositiveButton("确认一致", (d, i) -> host.work(() -> {
                    VoiceKeyStore.trust(host, state.fingerprint());
                    host.postMessage("本机已确认，请在 Duo 确认");
                }, "密钥已变更或不可用，请重新核对"));
                var window = builder.create();
                window.getWindow().addFlags(WindowManager.LayoutParams.FLAG_SECURE);
                window.show();
            });
        }, "请解锁后重试。若密钥已移除，请在「设备」重新配对");
    }

    void channel() {
        var options = PrivilegeChannelPreference.Channel.values();
        var names = new String[options.length];
        for (int i = 0; i < names.length; i++) names[i] = PrivilegeChannelPreference.label(options[i]);
        dialog("选择音频通道").setSingleChoiceItems(names, PrivilegeChannelPreference.get(host).ordinal(),
                (d, i) -> {
                    d.dismiss();
                    if (VoWLANGatewayService.busyForPairing()) { host.message("请在通话结束后切换"); return; }
                    ShizukuBridgeManager.get(host).setPrivilegeChannel(options[i]);
                    host.render();
                    host.refresh();
                }).show();
    }

    void volume() {
        var values = List.of("auto", "minimum", "preserve");
        dialog("远程通话时的本机音量").setSingleChoiceItems(
                new String[]{"自动", "尽量降低", "保留原音量"},
                values.indexOf(AppConfig.callAudioVolumeSelection(host)), (d, i) -> {
                    AppConfig.setCallAudioVolumeSelection(host, values.get(i));
                    ShizukuBridgeManager.get(host).refreshCallAudioVolumePolicy();
                    d.dismiss();
                }).show();
    }

    void mode() {
        boolean both = AppConfig.MODE_LOCAL_AND_PUSH.equals(AppConfig.mode(host));
        dialog("来电提醒").setSingleChoiceItems(new String[]{"本机静默", "同时提醒本机"}, both ? 1 : 0,
                (d, i) -> {
                    AppConfig.setMode(host, i == 0 ? AppConfig.MODE_REMOTE_SILENT : AppConfig.MODE_LOCAL_AND_PUSH);
                    d.dismiss();
                    host.render();
                }).show();
    }

    private EditText field(LinearLayout form, String title, String value, int inputType) {
        var label = new TextView(host);
        label.setText(title);
        form.addView(label);
        var field = new EditText(host);
        field.setInputType(inputType);
        field.setText(value);
        field.setContentDescription(title);
        form.addView(field);
        return field;
    }

    void network() {
        var form = new LinearLayout(host);
        form.setOrientation(LinearLayout.VERTICAL);
        int margin = LocalPhoneUI.dp(host, 22);
        form.setPadding(margin, margin / 2, margin, 0);
        var ranges = field(form, "附加私有网段（逗号分隔）", NetworkSettings.rangesText(host),
                InputType.TYPE_CLASS_TEXT | InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS);
        var control = field(form, "控制端口", "" + NetworkSettings.controlPort(host), InputType.TYPE_CLASS_NUMBER);
        var audio = field(form, "音频端口", "" + NetworkSettings.pcmPort(host), InputType.TYPE_CLASS_NUMBER);
        var pairing = field(form, "配对端口（0 为自动）", "" + NetworkSettings.pairingPort(host), InputType.TYPE_CLASS_NUMBER);
        var dialog = dialog("局域网设置").setView(LocalPhoneUI.scroll(host, form))
                .setNeutralButton("撤销直连", (d, which) -> dialog("撤销全部局域网配对？")
                        .setMessage("所有已配对的 Duo 与手表将无法直连，需要重新配对。保留历史、云端注册和云端密钥。")
                        .setPositiveButton("撤销全部", (confirm, button) -> host.work(() -> {
                            if (VoWLANGatewayService.busyForPairing()) {
                                host.postMessage("请在通话结束后撤销直连");
                                return;
                            }
                            VoWLANPairingStore.clear(host);
                            VoWLANGatewayService.restartAfterSettingsChange(host);
                            host.postMessage("已撤销局域网配对");
                        }, "无法撤销局域网配对")).show())
                .setPositiveButton("保存", null).show();
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener(v -> {
            if (VoWLANGatewayService.busyForPairing()) { host.message("请在通话结束后修改"); return; }
            String value = ranges.getText().toString().trim();
            for (String part : value.split("[,\\s]+")) {
                if (!part.isEmpty() && PrivateNetworkPolicy.parse(part) == null) {
                    ranges.setError("请填写 IPv4 地址或网段");
                    return;
                }
            }
            try {
                int c = port(control), a = port(audio), p = port(pairing);
                if (c == a || c == 0 || a == 0) throw new IllegalArgumentException();
                NetworkSettings.setRangesText(host, value);
                NetworkSettings.setPorts(host, c, a, p);
                VoWLANGatewayService.restartAfterSettingsChange(host);
                dialog.dismiss();
                host.message("已保存，正在恢复局域网连接");
            } catch (IllegalArgumentException invalid) {
                host.message("端口范围为 1024–65535，控制和音频端口不能相同");
            }
        });
    }

    private int port(EditText input) {
        int value = Integer.parseInt(input.getText().toString());
        if (!NetworkSettings.isUsablePort(value)) throw new IllegalArgumentException();
        return value;
    }

    /** Minimal confirmation surface required by ROLE_DIALER, also used for adding a call. */
    void dial(String prefill) {
        var phone = new EditText(host);
        phone.setInputType(InputType.TYPE_CLASS_PHONE);
        phone.setHint("电话号码");
        phone.setText(prefill);
        dialog("拨打电话").setView(phone).setPositiveButton("拨打", (d, i) -> {
            String number = SMSPayloadPolicy.normalizeDestination(phone.getText().toString());
            if (number.isEmpty()) { host.message("请输入有效号码"); return; }
            var telecom = host.getSystemService(TelecomManager.class);
            try {
                if (host.getSystemService(TelephonyManager.class).isEmergencyNumber(number)) {
                    String system = telecom.getSystemDialerPackage();
                    if (system == null || system.equals(host.getPackageName())) {
                        host.message("请直接使用系统紧急拨号");
                        return;
                    }
                    host.startActivity(new Intent(Intent.ACTION_DIAL, Uri.fromParts("tel", number, null))
                            .setPackage(system));
                    return;
                }
                if (missing(permission.CALL_PHONE)) { perform(Action.PHONE); return; }
                if (!host.getSystemService(RoleManager.class).isRoleHeld(RoleManager.ROLE_DIALER)) {
                    perform(Action.DIALER);
                    return;
                }
                telecom.placeCall(Uri.fromParts("tel", number, null), DefaultCallAccount.dialExtras(host));
            } catch (RuntimeException denial) { host.message("无法拨出，请检查通话卡与电话权限"); }
        }).show();
    }
}
