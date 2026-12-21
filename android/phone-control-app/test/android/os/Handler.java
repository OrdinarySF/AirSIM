package android.os;

public final class Handler {
    public Handler(Looper looper) {}
    // Synchronous by default. Cloud call tests can hold one queued Telecom callback.
    public static volatile java.util.concurrent.Executor dispatcher = Runnable::run;
    public void removeCallbacks(Runnable action) {}

    public boolean post(Runnable action) {
        dispatcher.execute(action);
        return true;
    }

    public boolean postDelayed(Runnable action, long delayMillis) {
        action.run();
        return true;
    }
}
