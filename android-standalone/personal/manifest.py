"""Personal keeps Telecom and SMS roles and drops the optional transports and exports."""
from pathlib import Path
import sys
import xml.etree.ElementTree as ET

namespace = 'http://schemas.android.com/apk/res/android'
ET.register_namespace('android', namespace)
android = '{' + namespace + '}'
name = android + 'name'
manifest = ET.parse(sys.argv[1])
root = manifest.getroot()
original = root.attrib['package']
package = original + '.personal'
root.set('package', package)
root.set(android + 'versionName', '0.9.11-personal.5')
root.set(android + 'versionCode', '161')
for item in root.findall('uses-permission'):
    if item.attrib[name].split('.')[-1] in {
        'READ_CONTACTS', 'READ_CALL_LOG', 'WRITE_CALL_LOG', 'MANAGE_OWN_CALLS',
        'FOREGROUND_SERVICE_PHONE_CALL', 'FOREGROUND_SERVICE_CONNECTED_DEVICE',
        'BLUETOOTH', 'BLUETOOTH_ADMIN', 'BLUETOOTH_CONNECT', 'BLUETOOTH_ADVERTISE',
    }:
        root.remove(item)

app = root.find('application')
app.set(android + 'label', 'AirSIM Personal')
app.set(android + 'debuggable', 'false')
app.set(android + 'allowBackup', 'false')
app.set(android + 'fullBackupContent', 'false')
app.set(android + 'dataExtractionRules', '@xml/data_extraction_rules')
entries = [app.attrib[name]]
for item in list(app):
    if item.tag not in ('receiver', 'activity', 'provider', 'service'):
        continue
    component = item.attrib[name]
    if component.split('.')[-1] in {'VoBLEGatewayService', 'LocalContactsActivity', 'DiagnosticExportProvider'}:
        app.remove(item)
        continue
    if item.tag == 'provider':
        key = android + 'authorities'
        item.set(key, item.attrib[key].replace(original, package))
    if component.startswith('com.airsim.'):
        entries.append(component)

manifest.write(sys.argv[2], encoding='utf-8', xml_declaration=True)
Path(sys.argv[2] + '.roots').write_text(''.join(entry + '\n' for entry in entries))
