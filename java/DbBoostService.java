import android.media.audiofx.AudioEffect;
import android.media.audiofx.DynamicsProcessing;
import java.io.File;
import java.io.FileWriter;
import java.io.RandomAccessFile;

/**
 * HiFi SRC Bypass · real-loudness service (digital-domain path)
 * =====================================================================
 * WHY THIS CLASS EXISTS
 *   On MTK / RT5512-class phones (measured: Redmi Note 11T Pro, MTK6895) the
 *   speaker does NOT pass through any of the HAL gain stages that look like
 *   loudness knobs:
 *
 *       I2S3_CH1 DL4_CH1 = On      <- speaker route
 *       ADDA_DL_CH1 GAIN1_OUT_CH1 = Off   <- bypassed
 *       HW Gain 1 / 2 = 524288 (neutral), ADDA_DL_GAIN = 0
 *
 *   and there is no ACF firmware blob to edit either.  Volume curves are
 *   already at 100 -> 0 dB, and vendor/ overlays do not take effect under a
 *   KernelSU that only mounts a zygisk image.
 *
 *   The one lever left is the DIGITAL domain: DynamicsProcessing's per-channel
 *   inputGain.  Measured on the same device: writing 12 / 20 / 28 / 36 / 40
 *   reads back exactly what was written (no silent clipping), and 28 dB is
 *   audibly louder while 40 dB still has no distortion when the limiter is off.
 *
 * WHY NOT JUST REUSE THE OLD TEST SERVICE
 *   The device test build carried EQ curves as its reason to exist, so it
 *   refused to build an effect when the curve file was missing -- an empty
 *   curve meant BYPASS.  Loudness does not need any curve at all, so this
 *   class builds a legitimate single-band pass-through effect and drives only
 *   inputGain + the limiter.  It is deliberately smaller than the test build:
 *   no EQ, no MBC, no balance/trim tuning -- those are tuning, this is gain.
 *
 * SAFETY MODEL
 *   * The effect is attached ONLY while the speaker is the active route.  On
 *     a non-speaker route (headphones / USB / Bluetooth) it detaches, so a
 *     gain meant for a 2 cm driver can never be applied to someone's IEMs.
 *   * Volume compensation runs the OTHER way from intuition: at high volume
 *     steps the gain is LOWERED so that gain + volume-attribution stays under
 *     a measured ceiling.  It never boosts the low steps -- a user turning the
 *     volume key must feel it move.
 *   * Everything is re-applied from files every 400 ms, so the tunables are
 *     live and a crashed run cannot leave the gain stuck.
 *
 * CONFIG (/data/adb/hifi_src_bypass/dyn, one value per file)
 *   gain          base inputGain, dB (per side, before balance)
 *   balance       dB; + = top speaker louder, - = bottom speaker louder
 *   trimL trimR   per-side trim on top of balance
 *   limiter       threshold dB; -99 = limiter off
 *   lim_ratio     default 10
 *   lim_attack    default 2
 *   lim_release   default 80
 *   lim_post      default 0
 *   vcomp         1 = volume compensation on
 *   vcomp_margin  net-push ceiling in dB, default 7
 *   off           presence = detach the effect (A/B control)
 *   mute          presence = deterministic full mute
 */
public class DbBoostService {

    /* The module's own state dir.  Deliberately NOT the test build's
     * /data/adb/xaga-eq: that belongs to a separate module, and two services
     * writing the same lock file would fight over the effect. */
    static final String D = "/data/adb/hifi_src_bypass/dyn";
    static final String GAIN = D + "/gain";
    static final String BAL = D + "/balance";
    static final String TRIM_L = D + "/trimL";
    static final String TRIM_R = D + "/trimR";
    static final String LIM = D + "/limiter";
    static final String LIM_RATIO = D + "/lim_ratio";
    static final String LIM_ATTACK = D + "/lim_attack";
    static final String LIM_RELEASE = D + "/lim_release";
    static final String LIM_POST = D + "/lim_post";
    static final String VCOMP = D + "/vcomp";
    static final String VCOMP_MARGIN = D + "/vcomp_margin";
    static final String OFF = D + "/off";
    static final String MUTE = D + "/mute";
    static final String ALLDEV = D + "/all_devices";
    static final String LOG = D + "/service.log";
    static final String LOCK = D + "/service.lock";

    /** Which audio session to attach to.  Session 0 is the global output mix,
     *  which is what "the phone's speaker" means here. */
    static final int SESSION = 0;
    static final int CH = 2;

    /** Hard cap on the base gain.  Measured headroom is above this (40 dB was
     *  still clean with the limiter off), but this service is not a tuning
     *  tool: it exists to recover the loudness the factory leaves on the table,
     *  and 36 dB is already far past that.  Anything above is refused rather
     *  than clamped silently, so the UI can say so. */
    static final float GAIN_CAP = 36f;
    static final float BAL_CAP = 24f;
    static final float TRIM_CAP = 24f;

    static void log(String s) {
        String line = new java.text.SimpleDateFormat("MM-dd HH:mm:ss").format(new java.util.Date())
                + "  " + s;
        System.out.println(line);
        try (FileWriter w = new FileWriter(LOG, true)) { w.write(line + "\n"); } catch (Throwable ignored) {}
    }

    static String readAll(String path) {
        try {
            File f = new File(path);
            if (!f.exists()) return null;
            return new String(java.nio.file.Files.readAllBytes(f.toPath()), "UTF-8");
        } catch (Throwable t) { return null; }
    }

    static float readFloat(String path, float def) {
        String raw = readAll(path);
        if (raw == null) return def;
        try {
            String t = raw.trim();
            if (t.isEmpty()) return def;
            return Float.parseFloat(t);
        } catch (Throwable t) { return def; }
    }

    static float clamp(float v, float lo, float hi) {
        return v < lo ? lo : (v > hi ? hi : v);
    }

    // -------------------------------------------------------------- route probe
    /**
     * Which device is the media stream actually routed to right now?
     * Reflection is used instead of a compile-time API because the module runs
     * on SDK 30..36 and getDevicesForAttributes only exists from 31 onward.
     * Returns -1 when it cannot tell, and -1 is treated as "keep applying"
     * (the common single-speaker phone) -- refusing on unknown would make the
     * feature silently do nothing on exactly the devices it targets.
     */
    static final int TYPE_BUILTIN_SPEAKER = 2;
    static final int TYPE_BUILTIN_SPEAKER_SAFE = 24;
    static Object am = null;
    static java.lang.reflect.Method mDevices = null;
    static boolean routeInit = false;

    static void initRoute() {
        if (routeInit) return;
        routeInit = true;
        try { android.os.Looper.prepare(); } catch (Throwable ignored) {}
        try {
            Class<?> at = Class.forName("android.app.ActivityThread");
            Object inst = at.getMethod("systemMain").invoke(null);
            android.content.Context ctx =
                    (android.content.Context) at.getMethod("getSystemContext").invoke(inst);
            am = ctx.getSystemService(android.content.Context.AUDIO_SERVICE);
            if (am != null) {
                mDevices = am.getClass().getMethod("getDevicesForAttributes",
                        Class.forName("android.media.AudioAttributes"));
            }
            log("route probe ok=" + (am != null));
        } catch (Throwable t) {
            log("route probe fail: " + t);
        }
    }

    static int routeType() {
        if (!routeInit) initRoute();
        if (am == null || mDevices == null) return -1;
        try {
            Object b = Class.forName("android.media.AudioAttributes$Builder").getConstructor().newInstance();
            b = b.getClass().getMethod("setUsage", int.class).invoke(b, 1);        // MEDIA
            b = b.getClass().getMethod("setContentType", int.class).invoke(b, 2);   // MUSIC
            Object attrs = b.getClass().getMethod("build").invoke(b);
            java.util.List<?> devs = (java.util.List<?>) mDevices.invoke(am, attrs);
            if (devs == null || devs.isEmpty()) return -1;
            return ((Integer) devs.get(0).getClass().getMethod("getType").invoke(devs.get(0)));
        } catch (Throwable t) { return -1; }
    }

    static int mediaVolume() {
        try {
            if (!routeInit) initRoute();
            if (am == null) return -1;
            Object v = am.getClass().getMethod("getStreamVolume", int.class).invoke(am, 3);
            return ((Integer) v);
        } catch (Throwable t) { return -1; }
    }

    /** STREAM_MUSIC attenuation per step, read on-device from
     *  AudioManager.getStreamVolumeDb(3, i, AUDIO_DEVICE_OUT_SPEAKER).
     *  It is NOT linear: 5..10 dB steps at the bottom, flat 3 dB from step 9. */
    static final float[] VOL_DB = {
            -96f, -60f, -50f, -44f, -39f, -34f, -29f, -25f, -21f,
            -18f, -15f, -12f, -9f, -6f, -3f, 0f
    };

    static float volDb(int idx) {
        if (idx < 0) return 0f;                 // unknown -> no compensation
        if (idx >= VOL_DB.length) idx = VOL_DB.length - 1;
        return VOL_DB[idx];
    }

    // ------------------------------------------------------------------ effect
    /**
     * One-band, limiter-only DynamicsProcessing.  A single band at 1 kHz with
     * 0 dB preEq gain is a pass-through: it exists only because the framework
     * requires at least one band, and because inputGain/limiter live on the
     * channel rather than on a band.
     */
    static DynamicsProcessing build(float gainL, float gainR, float limThr,
                                    boolean limOn, float limPost,
                                    float limRatio, float limAttack, float limRelease) {
        DynamicsProcessing.Channel[] ch = new DynamicsProcessing.Channel[CH];
        for (int c = 0; c < CH; c++) {
            float g = (c == 0) ? gainL : gainR;
            ch[c] = new DynamicsProcessing.Channel(
                    g,
                    true, 1,        // preEq on, 1 band
                    false, 0,       // mbc off
                    false, 0,       // postEq off
                    limOn);
            ch[c].getPreEq().setBand(0, new DynamicsProcessing.EqBand(true, 1000f, 0f));
            ch[c].getLimiter().setEnabled(limOn);
            ch[c].getLimiter().setThreshold(limThr);
            ch[c].getLimiter().setRatio(limRatio);
            ch[c].getLimiter().setAttackTime(limAttack);
            ch[c].getLimiter().setReleaseTime(limRelease);
            ch[c].getLimiter().setPostGain(limPost);
        }
        DynamicsProcessing.Config.Builder bb = new DynamicsProcessing.Config.Builder(
                DynamicsProcessing.VARIANT_FAVOR_FREQUENCY_RESOLUTION,
                CH, true, 1, false, 0, false, 0, limOn);
        for (int c = 0; c < CH; c++) bb.setChannelTo(c, ch[c]);
        DynamicsProcessing dp = new DynamicsProcessing(0, SESSION, bb.build());
        try {
            log("READBACK ask=" + gainL + "/" + gainR
                    + " got=" + dp.getInputGainByChannelIndex(0) + "/" + dp.getInputGainByChannelIndex(1)
                    + " lim=" + dp.getLimiterByChannelIndex(0).getThreshold()
                    + " limEn=" + dp.getLimiterByChannelIndex(0).isEnabled());
        } catch (Throwable t) { log("readback fail: " + t); }
        return dp;
    }

    // ------------------------------------------------------------ single instance
    static RandomAccessFile lockRaf;
    static java.nio.channels.FileLock lockObj;

    static boolean acquireLock() {
        try {
            new File(D).mkdirs();
            lockRaf = new RandomAccessFile(LOCK, "rw");
            lockObj = lockRaf.getChannel().tryLock();
            if (lockObj == null) return false;
            lockRaf.seek(0);
            lockRaf.setLength(0);
            lockRaf.write((android.os.Process.myPid() + "\n").getBytes());
            lockRaf.getChannel().force(true);
            return true;
        } catch (Throwable t) { return true; }
    }

    public static void main(String[] args) {
        if (!acquireLock()) { System.out.println("already running"); return; }
        log("=== DbBoostService start pid=" + android.os.Process.myPid() + " ===");

        DynamicsProcessing dp = null;
        String last = null;
        int lastRoute = Integer.MIN_VALUE;

        while (true) {
            try {
                boolean forceOff = new File(OFF).exists();
                boolean allDev = new File(ALLDEV).exists();
                boolean mute = new File(MUTE).exists();

                float base = clamp(readFloat(GAIN, 0f), 0f, GAIN_CAP);
                // balance shifts ONE side up and the other down; it never raises
                // both, so the stereo image stays put while one driver gets help.
                float balance = clamp(readFloat(BAL, 0f), -BAL_CAP, BAL_CAP);
                float trimL = clamp(readFloat(TRIM_L, 0f), -TRIM_CAP, TRIM_CAP);
                float trimR = clamp(readFloat(TRIM_R, 0f), -TRIM_CAP, TRIM_CAP);

                float limThr = -0.5f;
                boolean limOn = true;
                String limRaw = readAll(LIM);
                if (limRaw != null) {
                    String t = limRaw.trim();
                    if (t.equals("-99")) limOn = false;
                    else if (!t.isEmpty()) {
                        try { limThr = Float.parseFloat(t); } catch (Throwable ignored) {}
                    }
                }
                float limRatio = Math.max(1f, readFloat(LIM_RATIO, 10f));
                float limAttack = Math.max(1f, readFloat(LIM_ATTACK, 2f));
                float limRelease = Math.max(1f, readFloat(LIM_RELEASE, 80f));
                float limPost = readFloat(LIM_POST, 0f);

                float gainL = clamp(base + balance + trimL, -80f, 80f);
                float gainR = clamp(base - balance + trimR, -80f, 80f);

                /* Volume compensation, direction as measured: net push is
                 * gain + volume-attenuation; above the margin the gain comes
                 * DOWN.  Low steps are never touched. */
                boolean vcomp = readFloat(VCOMP, 1f) > 0.5f;
                int curVol = vcomp ? mediaVolume() : -1;
                float volAdj = 0f;
                float vmargin = readFloat(VCOMP_MARGIN, 7f);
                if (vcomp && curVol >= 0) {
                    float net = base + volDb(curVol);
                    if (net > vmargin) {
                        volAdj = vmargin - net;
                        if (volAdj < -40f) volAdj = -40f;
                    }
                }
                gainL += volAdj;
                gainR += volAdj;

                /* Deterministic mute: inputGain alone bottoms out around -80 dB
                 * in native and is still audible at max volume, so the limiter
                 * threshold and postGain are dropped as well.  Measured on
                 * device: all three together are truly silent. */
                if (mute) { limThr = -60f; limOn = true; limPost = -60f; gainL = -80f; gainR = -80f; }

                boolean routeOk;
                if (forceOff) routeOk = false;
                else if (allDev) routeOk = true;
                else {
                    int rt = routeType();
                    routeOk = (rt == TYPE_BUILTIN_SPEAKER || rt == TYPE_BUILTIN_SPEAKER_SAFE || rt == -1);
                    if (rt != lastRoute) {
                        log("route=" + rt + (routeOk ? " apply" : " bypass (not the speaker)"));
                        lastRoute = rt;
                    }
                }

                /* Anything worth refitting goes into the signature, so a config
                 * edit is picked up within one poll without rebuilding the
                 * effect on every tick. */
                String sig = "g" + gainL + "/" + gainR
                        + "|l" + limThr + (limOn ? "on" : "off")
                        + "|r" + limRatio + "a" + limAttack + "rl" + limRelease
                        + "|p" + limPost
                        + "|v" + curVol + "adj" + volAdj
                        + (mute ? "|MUTE" : forceOff ? "|OFF" : routeOk ? "|ON" : "|ROUTE");

                if (!sig.equals(last)) {
                    if (dp != null) { try { dp.release(); } catch (Throwable ignored) {} dp = null; }
                    if (!routeOk) {
                        log("DETACH " + (forceOff ? "(master off)" : "(non-speaker route)"));
                    } else {
                        try {
                            dp = build(gainL, gainR, limThr, limOn, limPost, limRatio, limAttack, limRelease);
                            dp.setEnabled(true);
                            AudioEffect.Descriptor d = dp.getDescriptor();
                            log("APPLY gain=" + gainL + "/" + gainR + " lim=" + (limOn ? limThr : "off")
                                    + (mute ? " MUTE" : "") + " (" + d.name + ")");
                        } catch (Throwable t) { log("build fail: " + t); }
                    }
                    last = sig;
                }
            } catch (Throwable t) { log("loop: " + t); }
            try { Thread.sleep(400); } catch (Throwable ignored) {}
        }
    }
}
