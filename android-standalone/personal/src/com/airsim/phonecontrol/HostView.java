package com.airsim.phonecontrol;

import android.app.Activity;
import android.graphics.Typeface;
import android.graphics.drawable.GradientDrawable;
import android.view.Gravity;
import android.view.View;
import android.widget.ImageView;
import android.widget.LinearLayout;
import android.widget.ScrollView;
import android.widget.TextView;
import java.util.function.Consumer;

import static android.view.ViewGroup.LayoutParams.*;
import static com.airsim.phonecontrol.HostState.*;

/** Grouped platform views shared by the overview, details and pairing sheet. */
final class HostView {
    final Activity activity;
    final int background, surface, primary, secondary, blue, green, caution, rule;
    final ScrollView scroll;
    private final boolean compact;
    private final LinearLayout body;
    private LinearLayout card;
    private final Consumer<Action> action;

    HostView(Activity activity, Consumer<Action> action) {
        this.activity = activity;
        this.action = action;
        compact = activity.getResources().getConfiguration().screenHeightDp < 680;
        boolean night = LocalPhoneUI.dark(activity);
        background = night ? 0xff000000 : 0xfff2f2f7;
        surface = night ? 0xff1c1c1e : 0xffffffff;
        primary = night ? 0xfffafafa : 0xff131416;
        secondary = night ? 0xffb5b5bc : 0xff62636b;
        blue = night ? 0xff62b0ff : 0xff0064d3;
        green = night ? 0xff60d990 : 0xff087847;
        caution = night ? 0xffffbf6b : 0xff995000;
        rule = night ? 0xff373739 : 0xffe9e9ee;
        body = column();
        int inset = Math.max(16, (activity.getResources().getConfiguration().screenWidthDp - 540) / 2);
        body.setPadding(dp(inset), dp(compact ? 6 : 16), dp(inset), dp(36));
        scroll = LocalPhoneUI.scroll(activity, body);
        scroll.setClipToPadding(true);
        scroll.setBackgroundColor(background);
        LocalPhoneUI.insets(activity, scroll);
    }

    private int dp(int value) { return LocalPhoneUI.dp(activity, value); }
    private LinearLayout column() {
        LinearLayout group = new LinearLayout(activity);
        group.setOrientation(LinearLayout.VERTICAL);
        return group;
    }
    private LinearLayout band() {
        LinearLayout group = new LinearLayout(activity);
        group.setGravity(Gravity.CENTER_VERTICAL);
        return group;
    }
    private LinearLayout.LayoutParams flex() { return new LinearLayout.LayoutParams(0, WRAP_CONTENT, 1); }
    private LinearLayout.LayoutParams gap(int top) {
        var layout = new LinearLayout.LayoutParams(MATCH_PARENT, WRAP_CONTENT);
        layout.topMargin = dp(top);
        return layout;
    }

    TextView text(String title, int size, int color, boolean bold) {
        TextView view = new TextView(activity);
        view.setText(title);
        view.setTextSize(size);
        view.setTextColor(color);
        view.setIncludeFontPadding(false);
        view.setLineSpacing(dp(2), 1f);
        if (bold) view.setTypeface(Typeface.DEFAULT_BOLD);
        return view;
    }

    void header(String title, Runnable back) {
        body.removeAllViews();
        card = null;
        var bar = band();
        if (back != null) {
            var previous = text("", 16, blue, false);
            previous.setContentDescription("返回");
            previous.setCompoundDrawables(LocalPhoneUI.icon(activity, "back", blue, 26), null, null, null);
            previous.setGravity(Gravity.CENTER_VERTICAL);
            previous.setOnClickListener(v -> back.run());
            bar.addView(previous, dp(48), dp(48));
        }
        var heading = text(title, back == null && !compact ? 32 : 26, primary, true);
        heading.setAccessibilityHeading(true);
        bar.addView(heading, flex());
        if (back == null) {
            var device = text("设备", 16, blue, false);
            device.setCompoundDrawables(LocalPhoneUI.icon(activity, "settings", blue, 19), null, null, null);
            device.setCompoundDrawablePadding(dp(5));
            device.setMinHeight(dp(48));
            device.setGravity(Gravity.CENTER_VERTICAL);
            device.setOnClickListener(v -> action.accept(Action.DEVICE));
            bar.addView(device);
        }
        body.addView(bar, gap(0));
    }

    void section(String title) {
        if (!title.isEmpty()) {
            var label = text(title, 14, secondary, false);
            label.setAccessibilityHeading(true);
            label.setPadding(dp(10), 0, 0, 0);
            body.addView(label, gap(compact ? 13 : 22));
        }
        card = column();
        var shape = new GradientDrawable();
        shape.setCornerRadius(dp(20));
        shape.setColor(surface);
        card.setBackground(shape);
        card.setClipToOutline(true);
        body.addView(card, gap(title.isEmpty() ? (compact ? 8 : 16) : 7));
    }

    void note(String detail) {
        var note = text(detail, 14, secondary, false);
        note.setPadding(dp(10), 0, dp(8), 0);
        body.addView(note, gap(9));
    }

    void button(String label, Runnable click) {
        newRow("", label, "", "", blue, click);
    }

    void item(String label, String detail, Runnable click) {
        newRow("", label, detail, "", primary, click);
    }

    void check(String label, Status result) {
        newRow("", label, result.text(), "", result.ready() ? green : blue,
                result.ready() ? null : () -> action.accept(result.repair()));
    }

    void newRow(String icon, String label, String detail, String value, int tone, Runnable click) {
        if (card.getChildCount() > 0) {
            View divider = new View(activity);
            divider.setBackgroundColor(rule);
            var line = new LinearLayout.LayoutParams(MATCH_PARENT, Math.max(1, dp(1) / 2));
            line.setMarginStart(dp(icon.isEmpty() ? 16 : 65));
            card.addView(divider, line);
        }
        var row = band();
        row.setMinimumHeight(dp(compact ? 48 : 54));
        int vertical = dp(compact ? 9 : 14);
        row.setPadding(dp(16), vertical, dp(14), vertical);
        if (!icon.isEmpty()) {
            var tile = new ImageView(activity);
            tile.setImageDrawable(LocalPhoneUI.icon(activity, icon, 0xffffffff, 22));
            tile.setPadding(dp(7), dp(7), dp(7), dp(7));
            int color = icon.equals("call") ? 0xff27ae60 : icon.equals("sms") ? 0xff087cf0 : 0xff5756d6;
            tile.setBackground(LocalPhoneUI.shape(activity, color, 11));
            var box = new LinearLayout.LayoutParams(dp(36), dp(36));
            box.setMarginEnd(dp(13));
            row.addView(tile, box);
        }
        var copy = column();
        copy.addView(text(label, icon.isEmpty() ? 16 : 18, detail.isEmpty() ? tone : primary, !icon.isEmpty()));
        if (!detail.isEmpty()) copy.addView(text(detail, 14, tone == primary ? secondary : tone, false), gap(4));
        row.addView(copy, flex());
        if (!value.isEmpty()) {
            var tag = text(value, 14, tone, false);
            tag.setPadding(dp(8), 0, 0, 0);
            row.addView(tag);
        }
        if (click != null) {
            var arrow = text("›", 23, secondary, false);
            arrow.setImportantForAccessibility(View.IMPORTANT_FOR_ACCESSIBILITY_NO);
            arrow.setPadding(dp(10), 0, 0, 0);
            row.addView(arrow);
            row.setOnClickListener(v -> click.run());
            row.setFocusable(true);
            row.setScreenReaderFocusable(true);
            row.setBackground(LocalPhoneUI.ripple(activity, surface, 0));
        }
        card.addView(row, gap(0));
    }

    void overview(HostState state, Runnable calls, Runnable messages) {
        header("AirSIM", null);
        var link = state.link();
        var connection = state.connection();
        section("");
        newRow("status", "Duo", link.description(), "", connection.ready() ? green : secondary,
                () -> action.accept(Action.DEVICE));
        if (!connection.ready()) button(connection.text(), () -> action.accept(connection.repair()));
        if (!link.paired()) note("配对后，可在 Duo 接听来电、收发短信。");

        section("转发");
        var phone = state.calls();
        var sms = state.messages();
        String phoneText = overviewDetail(state, phone, "来电转发");
        if (phone.ready() && !state.audio().ready()) phoneText = "来电通知已就绪 · " + state.audio().text();
        newRow("call", "电话", phoneText, "", state.audio().ready() ? green : caution, calls);
        newRow("sms", "短信", state.messageSummary(), "",
                sms.ready() && !state.pushProblem() ? green : caution, messages);

        section("本机 SIM 卡");
        var cards = state.cards();
        for (var line : state.lines()) {
            String carrier = line.carrier().isBlank() ? "" : " · " + line.carrier();
            newRow("", line.name() + carrier, line.summary(), "",
                    line.service() == Service.REGISTERED ? secondary : caution, null);
        }
        if (!cards.ready()) button(cards.text(), () -> action.accept(cards.repair()));
        if (!state.lines().isEmpty() || state.staleSelection()) {
            newRow("", "通话卡", "", state.defaultLine(), blue, () -> action.accept(Action.CHOOSE));
        }
        if (cards.repair() == Action.PHONE) note("授权后可识别卡槽、选择通话卡。");
        if (state.staleSelection()) note("原通话卡已停用或移除。重新选择后才能用默认线路拨出。");
    }

    private String overviewDetail(HostState state, Status status, String service) {
        if (!state.link().paired()) return "配对后可设置" + service;
        if (!state.cards().ready()) return service + "待检查";
        if (!state.connection().ready()) return service + "已暂停";
        return status.text();
    }

    TextView centered(String label, int size) {
        var field = text(label, size, primary, size > 20);
        field.setGravity(Gravity.CENTER);
        field.setPadding(dp(12), dp(12), dp(12), dp(12));
        card.addView(field, gap(0));
        return field;
    }
}
