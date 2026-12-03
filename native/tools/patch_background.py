import sys
p = "android/app/src/main/AndroidManifest.xml"
s = open(p, encoding="utf-8").read()
perms = [
    "android.permission.POST_NOTIFICATIONS",
    "android.permission.FOREGROUND_SERVICE",
    "android.permission.FOREGROUND_SERVICE_DATA_SYNC",
    "android.permission.WAKE_LOCK",
    "android.permission.REQUEST_IGNORE_BATTERY_OPTIMIZATIONS",
]
add = "".join(
    '    <uses-permission android:name="%s"/>\n' % x for x in perms if x not in s
)
if "<application" not in s or "</application>" not in s:
    sys.exit("application tag not found in manifest")
if add:
    s = s.replace("<application", add + "    <application", 1)
if ".ProgressService" not in s:
    svc = (
        '    <service android:name=".ProgressService" android:exported="false" '
        'android:foregroundServiceType="dataSync"/>\n    </application>'
    )
    s = s.replace("</application>", svc, 1)
open(p, "w", encoding="utf-8").write(s)
print("background permissions + service OK")
