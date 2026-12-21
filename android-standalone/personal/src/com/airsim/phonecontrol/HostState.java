package com.airsim.phonecontrol;

import java.util.List;

/** Immutable, non-secret presentation data. Never infer peer presence from a stored pairing. */
record HostState(Link link, Access access, Security security, List<Line> lines, boolean readable,
                 boolean staleSelection, String defaultLine, String channel) {
    enum Voice { ABSENT, PENDING, TRUSTED }
    enum Service { REGISTERED, OUT, UNKNOWN }
    enum Action {
        NONE, PAIR, NETWORK, RECONNECT, PHONE, DIALER, NOTIFICATIONS, AUDIO, VOICE,
        RECEIVE, SEND, CHOOSE, SIM_SETTINGS, DEVICE, APP, DEFAULT_SMS, READ, FULL_SCREEN
    }
    record Status(String text, Action repair) {
        boolean ready() { return repair == Action.NONE; }
    }
    record Line(String name, String carrier, Service service, int signal,
                boolean voice, boolean sms) {
        String summary() {
            String use = voice && sms ? "默认通话和短信" : voice ? "默认通话" : sms ? "默认短信" : "";
            String state = switch (service) {
                case REGISTERED -> signal < 0 ? "有服务" : "信号 " + signal + " / 4";
                case OUT -> "无服务";
                case UNKNOWN -> "服务未知";
            };
            return use.isEmpty() ? state : state + " · " + use;
        }
    }
    record Link(boolean paired, boolean cloud, boolean internet, boolean agent,
                boolean heartbeat, boolean commands, boolean listener, boolean recent, SMSPushStatus smsPush) {
        boolean relay() { return paired && cloud && internet && agent && heartbeat; }
        boolean direct() { return paired && agent && listener && recent; }
        String description() {
            if (!paired) return "尚未配对";
            if (direct()) return relay() ? "刚刚直连 · 云端已连接" : "刚刚通过局域网连接";
            if (relay()) return "已配对 · 主机已连接云端";
            if (listener) return "已配对 · 等待直连";
            if (!agent) return "已配对 · 等待主机启动";
            return "已配对 · 主机离线";
        }
    }
    record Access(boolean phone, boolean dialer, boolean call, boolean receive, boolean send,
                  boolean smsCapable, boolean read, boolean smsRole, boolean notifications,
                  boolean fullScreen, boolean audio) {}
    record Security(boolean callPush, boolean smsPush, boolean smsKey, Voice voice) {}

    static boolean recent(long now, long then) {
        return then > 0 && now >= then && now - then < 45_000;
    }

    Status connection() {
        if (!link.paired) return new Status("配对 Duo", Action.PAIR);
        if (!link.agent) return new Status("启动主机", Action.RECONNECT);
        if (link.direct() || link.relay()) return new Status(link.description(), Action.NONE);
        if (link.cloud && link.internet) return new Status("重新连接", Action.RECONNECT);
        if (!link.cloud && access.dialer && !access.audio) return new Status("连接通话音频", Action.AUDIO);
        if (!link.cloud && !access.dialer) return new Status("设为默认电话", Action.DIALER);
        return new Status("连接网络", Action.NETWORK);
    }

    Status cards() {
        if (!access.phone) return new Status("允许读取 SIM 卡", Action.PHONE);
        if (!readable) return new Status("无法读取 SIM 卡", Action.APP);
        if (lines.isEmpty()) return new Status("未检测到已启用的卡", Action.SIM_SETTINGS);
        if (lines.stream().allMatch(line -> line.service == Service.OUT))
            return new Status("暂无蜂窝服务", Action.SIM_SETTINGS);
        if (lines.stream().noneMatch(line -> line.service == Service.REGISTERED))
            return new Status("蜂窝服务待确认", Action.SIM_SETTINGS);
        return new Status(defaultLine, Action.NONE);
    }

    private Status prerequisite() {
        if (!cards().ready()) return cards();
        if (!connection().ready()) return connection();
        return null;
    }

    Status calls() {
        Status blocked = prerequisite();
        if (blocked != null) return blocked;
        if (!access.dialer) return new Status("设为默认电话", Action.DIALER);
        if (!access.notifications) return new Status("开启来电通知", Action.NOTIFICATIONS);
        if (!link.direct() && !security.callPush) return new Status("在 Duo 开启来电通知", Action.DEVICE);
        return new Status(link.direct() ? "局域网已就绪" : "云端通知已就绪", Action.NONE);
    }

    Status audio() {
        if (!calls().ready()) return calls();
        if (!access.audio) return new Status("连接通话音频", Action.AUDIO);
        if (!link.direct() && security.voice != Voice.TRUSTED)
            return new Status(security.voice == Voice.PENDING ? "核对通话指纹" : "检查通话密钥", Action.VOICE);
        if (!link.direct() && !link.commands) return new Status("恢复通话控制", Action.RECONNECT);
        return new Status("本机音频已就绪", Action.NONE);
    }

    Status outgoing() {
        if (!access.call) return new Status("允许拨打电话", Action.PHONE);
        if (staleSelection) return new Status("重新选择通话卡", Action.CHOOSE);
        return audio();
    }

    Status messages() {
        if (!access.smsCapable) return new Status("此设备不支持短信", Action.APP);
        Status blocked = prerequisite();
        if (blocked != null) return blocked;
        if (!access.receive) return new Status("允许接收短信", Action.RECEIVE);
        if (link.direct()) return new Status("局域网同步已就绪", Action.NONE);
        if (!security.smsKey) return new Status("检查短信密钥", Action.DEVICE);
        if (!security.smsPush) return new Status("在 Duo 开启短信通知", Action.DEVICE);
        return new Status("已配置加密转发", Action.NONE);
    }

    boolean pushProblem() {
        return link.cloud && switch (link.smsPush) {
            case PUSH_FAILED, RETRYING, REJECTED -> true;
            default -> false;
        };
    }

    String pushText() {
        return switch (link.smsPush) {
            case UNKNOWN -> "本次连接尚无推送回执";
            case PUSH_FAILED -> "云端推送失败 · 等待重试";
            case RETRYING -> "云端上传未确认 · 等待重试";
            case REJECTED -> "云端拒收短信 · 不再重试";
            case ACCEPTED -> "上次推送已获 APNs 接受";
            case RECOVERED -> "云端推送已恢复 · APNs 已接受重试";
            case DUPLICATE -> "云端已确认此前推送";
        };
    }

    String messageSummary() {
        if (pushProblem()) return pushText();
        if (!link.paired) return "配对后可设置短信同步";
        if (!cards().ready()) return "短信同步待检查";
        if (!connection().ready()) return "短信同步已暂停";
        Status sync = messages();
        if (sync.ready() && link.cloud && link.smsPush != SMSPushStatus.UNKNOWN) return pushText();
        return sync.text();
    }

    Status sending() {
        if (!access.smsCapable) return new Status("此设备不支持短信", Action.APP);
        if (!access.send) return new Status("允许发送短信", Action.SEND);
        if (!link.direct()) return new Status("需要局域网直连", Action.NETWORK);
        return cards().ready() ? new Status("局域网已就绪", Action.NONE) : cards();
    }
}
