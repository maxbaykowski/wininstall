#The install path for Windows Vista
#Vista's Windows PE has bcdedit, but no bcdboot, bootsect or DISM, so much more of the install is done from Linux,
#copying what Vista's own Setup does
#This file is sourced by wininstall.sh once the Windows version is known, and isn't meant to be run on its own
#See lib/paths/win7.sh for the hook functions every install path defines
function find_syslinux_mbr {
	#Distributions keep syslinux's MBR boot code in different places
	local i
	for i in /usr/share/syslinux/mbr.bin /usr/lib/syslinux/mbr/mbr.bin /usr/lib/syslinux/bios/mbr.bin /usr/share/syslinux/bios/mbr.bin; do
		#The MBR boot code area is exactly 440 bytes
		if [ -f "$i" ] && [ "$(stat -c %s "$i")" = 440 ]; then
			echo "$i"
			return 0
		fi
	done
	return 1
}
function write_mbr_bootcode {
	#Writes syslinux's MBR boot code to the disk, which starts the active partition's boot sector
	#Only the first 440 bytes are written, so the disk signature and partition table are left alone
	is_blk "$1"
	dd if="$syslinuxmbr" of="$1" bs=440 count=1 conv=notrunc status=none && sync
}
function copy_boot_files {
	#Windows Vista doesn't have bcdboot, so we copy the BIOS boot files the same way bcdboot would
	#bootmgr goes in the root of the system partition, and the rest of Windows\Boot\PCAT and the fonts go in \Boot
	#The BCD template becomes \Boot\BCD, which the Windows PE then finishes with bcdedit
	is_blk "$bootpart"
	is_blk "$datapart"
	mount --mkdir "$datapart" "$tempdir/windows" || return 1
	local system="$tempdir/windows" result=0
	if [ "$bootpart" != "$datapart" ]; then
		if ! mount --mkdir "$bootpart" "$tempdir/system"; then
			umount "$tempdir/windows"
			return 1
		fi
		system="$tempdir/system"
	fi
	mkdir -p "$system/Boot" &&
		cp -r "$tempdir/windows/Windows/Boot/PCAT/." "$system/Boot/" &&
		mv "$system/Boot/bootmgr" "$system/bootmgr" &&
		cp -r "$tempdir/windows/Windows/Boot/Fonts" "$system/Boot/" &&
		cp "$tempdir/bcdtemplate/BCD-Template" "$system/Boot/BCD" || result=1
	if [ "$bootpart" != "$datapart" ]; then
		umount "$tempdir/system" || result=1
	fi
	umount "$tempdir/windows" || result=1
	return "$result"
}
function relocate_vista_script {
	#Prints the Python script used by relocate_vista_image
	cat <<'EOF'
import os, re, sys, hivex
root = sys.argv[1]
def find(path):
	#NTFS is case insensitive, but Linux isn't, so each part of the path is matched without case
	current = root
	for part in path.split('/'):
		matches = [entry for entry in os.listdir(current) if entry.lower() == part.lower()]
		if not matches:
			return None
		current = os.path.join(current, matches[0])
	return current
def child(h, node, path):
	for part in path.split('\\'):
		node = h.node_get_child(node, part)
		if not node:
			return None
	return node
#The drive the image was captured from is the drive letter of SystemRoot
h = hivex.Hivex(find('Windows/System32/config/SOFTWARE'))
systemroot = h.value_string(h.node_get_value(child(h, h.root(), 'Microsoft\\Windows NT\\CurrentVersion'), 'SystemRoot'))
old = systemroot[0].upper()
if old == 'C':
	print('The image already uses drive C:')
	sys.exit(0)
#Only a drive letter that starts a path is changed, so text like "ID:\" is left alone
#Setup keeps the case of the letter, so d:\ becomes c:\ and D:\ becomes C:\
pattern = re.compile('(?<![A-Za-z0-9])([%s%s]):\\\\' % (old, old.lower()))
def replace(text):
	return pattern.sub(lambda match: ('C' if match.group(1).isupper() else 'c') + ':\\', text)
def fix_hive(path, system):
	h = hivex.Hivex(path, write=True)
	changed = 0
	nodes = [h.root()]
	while nodes:
		node = nodes.pop()
		nodes.extend(h.node_children(node))
		newvalues = []
		dirty = False
		for value in h.node_values(node):
			key = h.value_key(value)
			valuetype, data = h.value_value(value)
			newkey = replace(key)
			#Only string values are changed, which is what Setup does, binary values are caches Windows rebuilds
			if valuetype in (1, 2, 7) and len(data) % 2 == 0:
				text = data.decode('utf-16le', 'surrogatepass')
				newtext = replace(text)
				if newtext != text:
					data = newtext.encode('utf-16le', 'surrogatepass')
					dirty = True
					changed += 1
			if newkey != key:
				dirty = True
				changed += 1
			newvalues.append({'key': newkey, 't': valuetype, 'value': data})
		if dirty:
			h.node_set_values(node, newvalues)
	if system:
		#Setup clears its working directory before first boot, otherwise first boot tries to continue an install that was never started
		setup = h.node_get_child(h.root(), 'Setup')
		if setup:
			h.node_set_value(setup, {'key': 'WorkingDirectory', 't': 1, 'value': '\0'.encode('utf-16le')})
	h.commit(None)
	return changed
values = 0
for hive in ('Windows/System32/config/SYSTEM', 'Windows/System32/config/SOFTWARE', 'Windows/System32/config/DEFAULT',
		'Windows/System32/config/SAM', 'Windows/System32/config/SECURITY', 'Windows/System32/config/systemprofile/ntuser.dat',
		'Windows/ServiceProfiles/LocalService/NTUSER.DAT', 'Windows/ServiceProfiles/NetworkService/NTUSER.DAT', 'Users/Default/NTUSER.DAT'):
	path = find(hive)
	if path:
		values += fix_hive(path, hive.endswith('/SYSTEM'))
#Junctions and symbolic links store their targets as full paths, which ntfs-3g exposes as an extended attribute
#Junctions keep their names at offset 16, symbolic links have an extra flags field and keep them at offset 20
links = 0
def fix_link(path):
	try:
		data = bytearray(os.getxattr(path, 'system.ntfs_reparse_data', follow_symlinks=False))
	except OSError:
		return 0
	tag =int.from_bytes(data[0:4], 'little')
	if tag == 0xA0000003:
		base = 16
	elif tag == 0xA000000C:
		base = 20
	else:
		return 0
	dirty = False
	for field in (8, 12):
		offset = base + int.from_bytes(data[field:field + 2], 'little')
		length = int.from_bytes(data[field + 2:field + 4], 'little')
		name = data[offset:offset + length].decode('utf-16le', 'surrogatepass')
		#The new name is always the same length as the old one, so nothing else in the data moves
		newname = replace(name)
		if newname != name:
			data[offset:offset + length] = newname.encode('utf-16le', 'surrogatepass')
			dirty = True
	if dirty:
		os.setxattr(path, 'system.ntfs_reparse_data', bytes(data), follow_symlinks=False)
		return 1
	return 0
folders = [root]
while folders:
	with os.scandir(folders.pop()) as entries:
		for entry in entries:
			if entry.is_symlink():
				links += fix_link(entry.path)
			elif entry.is_dir(follow_symlinks=False):
				folders.append(entry.path)
print('Changed %d registry values and %d links from drive %s: to drive C:' % (values, links, old))
EOF
}
function relocate_vista_image {
	#Microsoft captured the Windows Vista images from drive D:, so thousands of registry values and every junction point to D:\
	#Vista Setup changes them to C:\ when it installs the image, so we have to do the same
	#Otherwise first boot looks for its files on whatever drive is D:, and setup stalls without showing an error
	#ntfs-3g is used directly because it lets us change where junctions point
	is_blk "$datapart"
	mkdir -p "$tempdir/relocate"
	ntfs-3g "$datapart" "$tempdir/relocate" || return 1
	local result=0
	relocate_vista_script | python3 - "$tempdir/relocate" || result=1
	umount "$tempdir/relocate" || result=1
	return "$result"
}
function find_bcd_template_leftovers {
	#Prints the GUID of every object in a BCD template that isn't one of the well-known objects Vista Setup copies
	#Object key names are stored as plain text in the hive, while values are stored as UTF-16, so only key names match
	#$1 is the path to the BCD template
	local wellknown='9dea862c-5cdd-4e70-acc1-f32b344d4795|b2721d73-1db4-4c62-bf78-c548a880142d|466f5a88-0af2-4f76-9038-095b170dc21c'
	#These are {globalsettings}, {bootloadersettings}, {resumeloadersettings}, {dbgsettings}, {emssettings} and {badmemory}
	wellknown+='|7ea2e1ac-2e61-4728-aaa3-896d9d0a9f0e|6efb52bf-1766-41db-a6b3-0ee5eff72bd7|1afa9c49-16ab-4a5c-901b-212802da9460'
	wellknown+='|4636856e-540f-4170-a130-a84776f4c654|0ce4991b-e6b3-4b16-b23c-5e0d9250e5d9|5189b25c-5558-4bf2-bca4-289b11bd29e2'
	grep -aoE '\{[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\}' "$1" | tr 'A-F' 'a-f' | sort -u | grep -vE "$wellknown"
}
function generate_install_script_vista {
	#Windows Vista's PE has bcdedit but no bcdboot, so we build the BCD store the way Vista Setup does
	#Setup starts from Windows\System32\config\BCD-Template, which copy_boot_files has copied to S:\Boot\BCD
	#The template holds the settings objects every entry inherits from, plus {bootmgr}, {memdiag} and {ntldr}
	#It also holds leftover entries from Microsoft's build machines, which Setup doesn't copy, so we delete them
	#Then, like Setup, we create a new entry for Windows and one for resuming from hibernation
	#The MBR boot code was written from Linux, and Vista's PE has no bootsect, so we use the ISO's copy at X:\
	if [ "$bootnum" = "$datanum" ] && [ "$bootpart" = "$datapart" ]; then
		local windowsletter=S
	else
		local windowsletter=W
	fi
	#Choosing the GUIDs here means we don't have to read them back from bcdedit's output
	local osloader="{$(cat /proc/sys/kernel/random/uuid)}" resume="{$(cat /proc/sys/kernel/random/uuid)}"
	local bcd='bcdedit /store S:\Boot\BCD' leftover
	cat <<EOF
@echo off
diskpart /s X:\mountparts
$(batch_check_fatal "diskpart")
EOF
	#Deleting the leftovers is best effort, and each one is checked for first so a missing entry isn't an error
	while IFS= read -r leftover; do
		cat <<EOF
$bcd /enum $leftover > NUL 2>&1
if not errorlevel 1 $bcd /delete $leftover
EOF
	done < <(find_bcd_template_leftovers "$tempdir/bcdtemplate/BCD-Template")
	cat <<EOF
$(batch_command_fatal "bcdedit bootmgr device" "$bcd /set {bootmgr} device partition=S:")
$(batch_command_fatal "bcdedit bootmgr path" "$bcd /deletevalue {bootmgr} path")
$(batch_command_fatal "bcdedit timeout" "$bcd /timeout 30")
$(batch_command_fatal "bcdedit memdiag device" "$bcd /set {memdiag} device partition=S:")
$(batch_command_fatal "bcdedit memdiag description" "$bcd /set {memdiag} description \"Windows Memory Diagnostic\"")
$(batch_command_fatal "bcdedit ntldr device" "$bcd /set {ntldr} device partition=S:")
$(batch_command_fatal "bcdedit ntldr description" "$bcd /set {ntldr} description \"Earlier Version of Windows\"")
$(batch_command_fatal "bcdedit create osloader" "$bcd /create $osloader /d \"Microsoft Windows Vista\" /application osloader")
$(batch_command_fatal "bcdedit osloader device" "$bcd /set $osloader device partition=$windowsletter:")
$(batch_command_fatal "bcdedit osloader osdevice" "$bcd /set $osloader osdevice partition=$windowsletter:")
$(batch_command_fatal "bcdedit osloader path" "$bcd /set $osloader path \\Windows\\system32\\winload.exe")
$(batch_command_fatal "bcdedit osloader systemroot" "$bcd /set $osloader systemroot \\Windows")
$(batch_command_fatal "bcdedit osloader inherit" "$bcd /set $osloader inherit {bootloadersettings}")
$(batch_command_fatal "bcdedit osloader locale" "$bcd /set $osloader locale en-US")
$(batch_command_fatal "bcdedit osloader nx" "$bcd /set $osloader nx OptIn")
$(batch_command_fatal "bcdedit osloader detecthal" "$bcd /set $osloader detecthal yes")
$(batch_command_fatal "bcdedit displayorder" "$bcd /displayorder $osloader")
$(batch_command_fatal "bcdedit default" "$bcd /default $osloader")
$(batch_command_fatal "bcdedit toolsdisplayorder" "$bcd /toolsdisplayorder {memdiag}")
EOF
	#Windows can boot without the resume entry, so its steps are only warnings
	cat <<EOF
$bcd /create $resume /d "Windows Resume Application" /application resume
$(batch_check_warning "bcdedit create resume")
$bcd /set $resume device partition=$windowsletter:
$(batch_check_warning "bcdedit resume device")
$bcd /set $resume path \\Windows\\system32\\winresume.exe
$(batch_check_warning "bcdedit resume path")
$bcd /set $resume filedevice partition=$windowsletter:
$(batch_check_warning "bcdedit resume filedevice")
$bcd /set $resume filepath \\hiberfil.sys
$(batch_check_warning "bcdedit resume filepath")
$bcd /set $resume inherit {resumeloadersettings}
$(batch_check_warning "bcdedit resume inherit")
$bcd /set $resume locale en-US
$(batch_check_warning "bcdedit resume locale")
$bcd /set $osloader resumeobject $resume
$(batch_check_warning "bcdedit osloader resumeobject")
$(batch_command_fatal "bootsect" 'X:\bootsect.exe /nt60 S:')
attrib +s +h S:\bootmgr
$(batch_check_warning "Hiding bootmgr")
attrib +s +h S:\Boot
$(batch_check_warning "Hiding the Boot folder")
EOF
	if [ "$drivers" ]; then
		#Vista has no DISM, so instead of adding the drivers to the image we point Windows at them
		#DevicePath lists the folders Windows searches when it finds new hardware, including on first boot
		#Vista searches all subfolders of these folders, so listing \drivers covers whole driver packs
		#%% stops the PE from expanding the variables, so Windows gets them literally
		#The value is only set if the hive loaded, so it can never be written to Windows PE's own registry instead
		cat <<EOF
reg load HKLM\WININSTALL_SOFTWARE $windowsletter:\Windows\System32\config\SOFTWARE && reg add HKLM\WININSTALL_SOFTWARE\Microsoft\Windows\CurrentVersion /v DevicePath /t REG_EXPAND_SZ /d "%%SystemRoot%%\inf;%%SystemDrive%%\drivers" /f
$(batch_check_warning "Setting the driver search path")
reg unload HKLM\WININSTALL_SOFTWARE
$(batch_check_warning "Unloading the Windows registry")
EOF
	fi
	#This is only reached if every required step succeeded
	cat <<EOF
> L:\status.txt echo SUCCESS
EOF
}
function finish_vista_bcd_script {
	#Prints the Python script used by finish_vista_bcd
	cat <<'EOF'
import sys, hivex
h = hivex.Hivex(sys.argv[1], write=True)
objects = h.node_get_child(h.root(), 'Objects')
def integer(number):
	return number.to_bytes(8, 'little')
def string(text):
	return (text + '\0').encode('utf-16le')
def set_element(obj, element, valuetype, data):
	elements = h.node_get_child(obj, 'Elements')
	node = h.node_get_child(elements, element) or h.node_add_child(elements, element)
	h.node_set_value(node, {'key': 'Element', 't': valuetype, 'value': data})
#These are the setup elements Vista Setup adds to the entries it creates, which bcdedit has no names for
#Specialize reads the device type element (45000001) to know which partition each entry belongs to
#1 means the system partition and 2 means the partition Windows is on
#The relative path element (42000002) is the path of the program inside the Windows folder
osloader = [('42000002', 1, string('\\system32\\winload.exe')), ('45000001', 3, integer(2)),
	('47000005', 3, bytes.fromhex('04000012000000000300000000000000'))]
resume = [('42000002', 1, string('\\system32\\winresume.exe')), ('45000001', 3, integer(2)), ('46000004', 3, b'\x01')]
changed = 0
for obj in h.node_children(objects):
	description = h.node_get_child(obj, 'Description')
	if not description or not h.node_get_child(obj, 'Elements'):
		continue
	objtype = h.value_dword(h.node_get_value(description, 'Type'))
	#The template stores the device type of {bootmgr}, {memdiag} and {ntldr} as a single byte
	#Integer elements are 8 bytes, and Setup writes them that way when it copies them, so we do the same
	devicetype = h.node_get_child(h.node_get_child(obj, 'Elements'), '45000001')
	if devicetype:
		valuetype, data = h.value_value(h.node_get_value(devicetype, 'Element'))
		if len(data) < 8:
			set_element(obj, '45000001', 3, data.ljust(8, b'\0'))
			changed += 1
	#0x10200003 is a Windows boot loader and 0x10200004 is a resume application
	for element in {0x10200003: osloader, 0x10200004: resume}.get(objtype, []):
		set_element(obj, *element)
		changed += 1
#Specialize refuses to use the store unless it's marked as the system store, with System and TreatAsSystem set to 1
#Setup creates the store that way, but the template and stores made with bcdedit /createstore aren't marked
#The template also has a GUID cache that Setup doesn't copy, so the root Description is made to match Setup's
description = h.node_get_child(h.root(), 'Description')
rootvalues = [{'key': h.value_key(value), 't': h.value_value(value)[0], 'value': h.value_value(value)[1]}
	for value in h.node_values(description) if h.value_key(value) not in ('KeyName', 'System', 'TreatAsSystem', 'GuidCache')]
rootvalues += [{'key': 'KeyName', 't': 1, 'value': string('BCD00000000')}, {'key': 'System', 't': 4, 'value': (1).to_bytes(4, 'little')},
	{'key': 'TreatAsSystem', 't': 4, 'value': (1).to_bytes(4, 'little')}]
h.node_set_values(description, rootvalues)
h.commit(None)
print('Set %d setup elements in the boot configuration and marked it as the system store' % changed)
EOF
}
function finish_vista_bcd {
	#Vista's specialize step needs the store marked as the system store, and the setup elements Vista Setup adds
	#bcdedit can't set any of these, so this runs from Linux after the Windows PE has created the boot entries
	is_blk "$bootpart"
	mkdir -p "$tempdir/bcd"
	ntfs-3g "$bootpart" "$tempdir/bcd" || return 1
	local result=0
	finish_vista_bcd_script | python3 - "$tempdir/bcd/Boot/BCD" || result=1
	umount "$tempdir/bcd" || result=1
	return "$result"
}
function path_prepare {
	#Vista only partly supports UEFI, so it's always installed in BIOS mode
	if [ "$fw" != "bios" ]; then
		echo "Warning: Installing Windows $majorversion on UEFI firmware is unsupported, reverting to BIOS" 1>&2
		fw="bios"
		read -t 1
	fi
	#Vista is installed to a single partition, which is also what Vista Setup creates
	singlepartition=1
	#Check everything Vista needs before any disk is touched
	#Vista's bootsect can't always write MBR boot code, so we use syslinux's instead
	if ! syslinuxmbr="$(find_syslinux_mbr)"; then
		echo "Error: Windows Vista requires syslinux's mbr.bin. Please install syslinux." 1>&2
		exit 1
	fi
	#Vista's PE has no bootsect, so it has to come from the ISO
	bootsectexe="$(find "$tempdir/iso/boot" -maxdepth 1 -iname bootsect.exe -print -quit 2>/dev/null)"
	if [ -z "$bootsectexe" ]; then
		echo "Error: ISO does not contain boot/bootsect.exe, which is required for Windows Vista" 1>&2
		exit 1
	fi
	#Moving the image from drive D: to drive C: needs Python's hivex module to edit the registry
	if ! python3 -c 'import hivex' 2>/dev/null; then
		echo "Error: Windows Vista requires Python 3 with the hivex module. Please install python3-hivex." 1>&2
		exit 1
	fi
}
function path_check_disk {
	#Vista can't use removable media or NVMe drives
	check_legacy_disk "$1"
}
function path_detect_recovery {
	#Windows Vista's images don't contain a recovery environment at all
	winre=""
}
function path_after_partition {
	if ! write_mbr_bootcode "$disk"; then
		echo "Error: Failed to write MBR boot code to $disk" 1>&2
		exit 1
	fi
}
function path_generate_install_script {
	#Vista's PE has no bootsect, so we put the ISO's copy in the root of the PE
	cp "$bootsectexe" "$tempdir/scripts/bootsect.exe" || return 1
	#The BCD store is built from the template in the image being installed, the same as Vista Setup does
	#copy_boot_files copies it into place, and generate_install_script_vista reads it to find the leftover entries
	mkdir -p "$tempdir/bcdtemplate"
	WIMLIB_IMAGEX_IGNORE_CASE=1 wimlib-imagex extract "$wimpath" "$image" /Windows/System32/config/BCD-Template --dest-dir="$tempdir/bcdtemplate" --no-acls >/dev/null || return 1
	[ -f "$tempdir/bcdtemplate/BCD-Template" ] || return 1
	generate_install_script_vista >"$tempdir/scripts/install.bat"
}
function path_before_apply {
	:
}
function path_after_apply {
	echo "Copying boot files..."
	copy_boot_files
	echo "Moving Windows from drive D: to drive C:..."
	if ! relocate_vista_image; then
		echo "Error: failed to move Windows to drive C:" 1>&2
		exit 1
	fi
}
function path_after_pe {
	#Windows Vista's boot configuration is finished from Linux once the Windows PE has created the boot entries
	echo "Finishing the boot configuration..."
	if ! finish_vista_bcd; then
		echo "Error: failed to finish the Windows Vista boot configuration" 1>&2
		return 1
	fi
}
