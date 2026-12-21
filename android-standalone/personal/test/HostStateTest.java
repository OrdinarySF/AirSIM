package com.airsim.phonecontrol;

import java.util.List;
import static com.airsim.phonecontrol.HostState.*;
import static com.airsim.phonecontrol.SMSPushStatus.*;

public final class HostStateTest {
    private static int count;
    private static void check(boolean ok) {
        count++;
        if (!ok) throw new AssertionError("case " + count);
    }
    static HostState healthy() {
        return new HostState(new Link(true,true,true,true,true,true,true,true,UNKNOWN),
                new Access(true,true,true,true,true,true,true,false,true,true,true),
                new Security(true,true,true,Voice.TRUSTED),
                List.of(new Line("SIM 1","示例移动",Service.REGISTERED,4,true,false),
                        new Line("SIM 2","示例电信",Service.REGISTERED,3,false,true)),
                true,false,"SIM 1","Shizuku");
    }
    private static HostState with(Link link, Security keys) {
        var base = healthy();
        return new HostState(link,base.access(),keys,base.lines(),true,false,"SIM 1","Shizuku");
    }
    public static void main(String[] args) {
        var good = healthy();
        check(good.calls().ready() && good.audio().ready() && good.outgoing().ready());
        check(good.messages().ready() && good.sending().ready());
        check(good.lines().get(0).summary().contains("默认通话"));
        check(good.lines().get(1).summary().contains("默认短信"));
        var cloud = new Link(true,true,true,true,true,true,true,false,UNKNOWN);
        check(!cloud.direct() && cloud.relay());
        var waiting = with(cloud,good.security());
        check(waiting.pushText().contains("尚无") && !waiting.messageSummary().contains("成功"));
        for (boolean direct : new boolean[]{true, false}) {
            for (boolean heartbeat : new boolean[]{true, false}) {
                var error = with(new Link(true,true,true,true,heartbeat,true,true,direct,PUSH_FAILED),good.security());
                check(error.pushProblem() && error.messageSummary().equals("云端推送失败 · 等待重试"));
                check(error.messageSummary().equals(error.pushText()));
                check(error.sending().ready() == direct);
                if (direct) check(error.messages().text().contains("局域网"));
            }
        }
        var retried = with(new Link(true,true,true,true,true,true,true,false,RECOVERED),good.security());
        check(!retried.pushProblem() && retried.messageSummary().contains("已恢复"));
        var duplicate = with(new Link(true,true,true,true,true,true,true,false,DUPLICATE),good.security());
        check(duplicate.pushText().contains("此前") && !duplicate.pushText().contains("已恢复"));
        var terminal = with(new Link(true,true,true,true,true,true,true,false,REJECTED),good.security());
        check(terminal.pushProblem() && !terminal.messageSummary().contains("等待重试"));
        var offline = with(new Link(true,false,true,true,true,true,true,true,PUSH_FAILED),good.security());
        check(!offline.pushProblem() && offline.messageSummary().contains("局域网"));
        check(with(cloud,good.security()).sending().repair() == Action.NETWORK);
        var noKeys = new Security(true,true,false,Voice.ABSENT);
        check(with(cloud,noKeys).audio().repair() == Action.VOICE);
        check(!with(cloud,noKeys).messages().ready());
        check(with(good.link(),noKeys).messages().ready());
        check(with(cloud,new Security(true,true,true,Voice.PENDING)).audio().repair() == Action.VOICE);
        check(!with(cloud,new Security(false,false,true,Voice.TRUSTED)).calls().ready());
        check(!with(cloud,new Security(true,false,true,Voice.TRUSTED)).messages().ready());
        var unpaired = new Link(false,true,true,true,true,true,true,true,UNKNOWN);
        check(!unpaired.direct() && !unpaired.relay());
        check(with(unpaired,noKeys).connection().repair() == Action.PAIR);
        var down = new Link(true,true,false,true,true,true,false,false,UNKNOWN);
        check(!down.relay() && with(down,noKeys).calls().repair() == Action.NETWORK);
        var back = new Link(true,true,true,true,false,false,false,false,UNKNOWN);
        check(with(back,noKeys).connection().repair() == Action.RECONNECT);
        check(with(cloud,good.security()).audio().ready());
        check(!with(new Link(true,true,true,true,true,false,false,false,UNKNOWN),good.security()).audio().ready());
        check(!with(new Link(true,true,true,false,true,true,true,true,UNKNOWN),good.security()).calls().ready());
        var missing = new Access(false,false,false,false,false,true,false,false,false,false,false);
        check(new HostState(cloud,missing,noKeys,List.of(),false,false,"","").cards().repair() == Action.PHONE);
        var noCard = new HostState(cloud,good.access(),noKeys,List.of(),true,false,"","");
        check(noCard.cards().repair() == Action.SIM_SETTINGS && !noCard.messages().ready());
        var removed = new HostState(cloud,good.access(),good.security(),good.lines(),true,true,"","");
        check(removed.outgoing().repair() == Action.CHOOSE && removed.calls().ready());
        check(!recent(45_100,100) && recent(45_099,100) && !recent(9,10));
        var unknown = new Line("SIM", "", Service.UNKNOWN, -1,false,false);
        check(!new HostState(cloud,good.access(),good.security(),List.of(unknown),true,false,"","").calls().ready());
        System.out.println("HostStateTest passed: " + count + " checks");
    }
}
