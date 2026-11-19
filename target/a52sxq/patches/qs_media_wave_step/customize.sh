# One UI media player wave: stepX 2 -> 8 (see module.prop).
# Idea: com.samsung.music.qs.lagfix by DanGLVK (Apache-2.0), which does the same for the older audiovisseekbar
# renderer. The 8.5 donor has no colorfulwave/WaveTuning any more: the quick panel and the Now bar use
# com.android.systemui.media.audiovisseekbar again, and its MultiWaveAreaTrackRenderer clamps stepX to 1..8.
DECODE_APK "system_ext" "priv-app/SystemUI/SystemUI.apk"
python3 - "$APKTOOL_DIR/system_ext/priv-app/SystemUI/SystemUI.apk" << 'PYEOF' || ABORT "Failed to raise the media wave step"
import glob, sys
A = sys.argv[1]
R = "com/android/systemui/media/audiovisseekbar/renderer/track/auto/MultiWaveAreaTrackRenderer"
MARK = "    const/16 p1, 0x8  # k4 stepX\n\n"

f = glob.glob(A + "/smali*/" + R + ".smali")
assert len(f) == 1, "MultiWaveAreaTrackRenderer.smali: %d" % len(f)
s = open(f[0]).read()
if MARK in s:
    print("  - MultiWaveAreaTrackRenderer stepX default already 8")
else:
    # The constructor sets numWaves (2) and stepX from the same scratch register p1 after the base constructor
    # call consumed the View parameter, so raising p1 right before the stepX assignment leaves numWaves alone.
    PAT = "    iput p1, p0, L%s;->stepX:I\n" % R
    assert s.count(PAT) == 1, "stepX assignment: %d" % s.count(PAT)
    assert "    const/4 p1, 0x2\n" in s, "numWaves default changed"
    s = s.replace(PAT, MARK + PAT)
    assert s.count(MARK) == 1
    open(f[0], "w").write(s)
    print("  - MultiWaveAreaTrackRenderer stepX default 2 -> 8")
PYEOF
