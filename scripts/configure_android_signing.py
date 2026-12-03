from pathlib import Path

kts = Path('android/app/build.gradle.kts')
groovy = Path('android/app/build.gradle')
path = kts if kts.exists() else groovy
if not path.exists():
    raise SystemExit('Android app Gradle file not found')

s = path.read_text(encoding='utf-8')
if path.suffix == '.kts':
    imports = 'import java.io.FileInputStream\nimport java.util.Properties\n\n'
    if 'import java.util.Properties' not in s:
        s = imports + s
    props = '''
val keystoreProperties = Properties()
val keystorePropertiesFile = rootProject.file("key.properties")
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(FileInputStream(keystorePropertiesFile))
}

'''
    if 'val keystoreProperties = Properties()' not in s:
        s = s.replace('android {', props + 'android {', 1)
    signing = '''
    signingConfigs {
        create("release") {
            keyAlias = keystoreProperties["keyAlias"] as String
            keyPassword = keystoreProperties["keyPassword"] as String
            storeFile = file(keystoreProperties["storeFile"] as String)
            storePassword = keystoreProperties["storePassword"] as String
        }
    }
'''
    if 'create("release")' not in s:
        s = s.replace('android {', 'android {\n' + signing, 1)
    s = s.replace('signingConfig = signingConfigs.getByName("debug")',
                  'signingConfig = signingConfigs.getByName("release")')
else:
    imports = 'import java.util.Properties\nimport java.io.FileInputStream\n\n'
    if 'import java.util.Properties' not in s:
        s = imports + s
    props = '''
def keystoreProperties = new Properties()
def keystorePropertiesFile = rootProject.file("key.properties")
if (keystorePropertiesFile.exists()) {
    keystoreProperties.load(new FileInputStream(keystorePropertiesFile))
}

'''
    if 'def keystoreProperties = new Properties()' not in s:
        s = s.replace('android {', props + 'android {', 1)
    signing = '''
    signingConfigs {
        release {
            keyAlias keystoreProperties['keyAlias']
            keyPassword keystoreProperties['keyPassword']
            storeFile keystoreProperties['storeFile'] ? file(keystoreProperties['storeFile']) : null
            storePassword keystoreProperties['storePassword']
        }
    }
'''
    if 'signingConfigs {' not in s:
        s = s.replace('android {', 'android {\n' + signing, 1)
    s = s.replace('signingConfig signingConfigs.debug', 'signingConfig signingConfigs.release')

if path.suffix == '.kts' and 'signingConfig = signingConfigs.getByName("release")' not in s:
    raise SystemExit('Could not set Kotlin release signing config')
if path.suffix != '.kts' and 'signingConfig signingConfigs.release' not in s:
    raise SystemExit('Could not set Groovy release signing config')
path.write_text(s, encoding='utf-8')
print(f'Configured stable release signing in {path}')
