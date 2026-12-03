import sys
p = "android/app/src/main/AndroidManifest.xml"
s = open(p, encoding="utf-8").read()
if "android.intent.action.SEND" not in s:
    s = s.replace('android:launchMode="singleTop"', 'android:launchMode="singleTask"')
    s = s.replace('android:taskAffinity=""', "")
    flt = (
        "<intent-filter>\n"
        '                <action android:name="android.intent.action.SEND"/>\n'
        '                <category android:name="android.intent.category.DEFAULT"/>\n'
        '                <data android:mimeType="text/plain"/>\n'
        "            </intent-filter>\n"
        "        </activity>"
    )
    if "</activity>" not in s:
        sys.exit("MainActivity </activity> not found in manifest")
    s = s.replace("</activity>", flt, 1)
    open(p, "w", encoding="utf-8").write(s)
print("share intent filter OK")
