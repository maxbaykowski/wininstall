#!/bin/bash
#This script allows a Linux only installation of Windows, using tools like wimlib and disk
#formatting utilities.
#QEMU is used to start a small Windows PE environment which uses
#You need the folowing utilities in order to run this script:
#awk to parse command line output
#dosfstools for handling of FAT partitions. A FAT32 EFI System Partition is required on GPT
#formatted disks.
#mkisofs (required to generate a Windows PE image to cary out steps Linux can't do)
#ntfs-3g for handling of NTFS partitions
#qemu-system-x86_64 to run the generated Windows PE image
#sfdisk for the automated partitioning of disks
#wimlib for manipulation and extraction of WIM files
#xmlstarlet for parsing XML data in WIM images
#Hardware virtualization will greatly speed up the process of running the Windows PE in QEMU
set -o pipefail
#Define functions
function align_down {
	#Check if the disk is a block device
	is_blk "$2"
	local alignment=$(alignment_value "$2")
	#Print the alignment
	echo "$((($1 / $alignment) * $alignment))"
}
function align_up {
	#Check if the disk is a block device
	is_blk "$2"
	local alignment="$(alignment_value "$2")"
	#Print the alignment
	echo "$(((($1 + ($alignment - 1)) / $alignment) * $alignment))"
}
function alignment_value {
	#Check if the disk is a block device
	is_blk "$1"
	#Get the logical sector size of the disk
	local sectorsize="$(cat /sys/block/$(basename "$1")/queue/hw_sector_size)"
	#Now we multiply 1024*1024 for an alignment of 1 MiB, and devide that by our sector size
	echo "$((1024 * 1024 / $sectorsize))"
}
function ask_driver_dir {
	while [ -z "$driverfolder" ]; do
		#Prompt the user for the ISO file path
		echo "Please enter the path to the folder containing drivers" 1>&2
		read -e driverfolder
		clear 1>&2
		sleep 0.2
						#Checks
		if [ -z "$driverfolder" ]; then
			#User didn't input anything
			echo "Error: you didn't input anything. Try again." 1>&2
			#Unset driverfolder so the loop will restart
			unset driverfolder
		elif [ -f "$driverfolder" ]; then
			#Path is not a directory
			echo "Error: $driverfolder: Not a directory" 1>&2
			unset driverfolder
		elif [ ! -e "$driverfolder" ]; then
			#The user typed input, but the path is invalid
			echo "Error: $driverfolder: No such file or directory" 1>&2
			#Again we unset the driverfolder variable
			unset driverfolder
		fi
		#If the loop has come this far then the directory exists
	done
	#Relative paths are accepted when typing the driver path, but we use realpath when printing it to stdout to avoid errors
	local driverfolder="$(realpath "$driverfolder")"
	echo $driverfolder
}
function autodetect_windows_version {
	#We use a little trick to get the major Windows version in the ISO
	local majorversion="$(xmlstarlet sel -t -m '/WIM/IMAGE' -v 'NAME' -n "$tempdir/wiminfo.xml" | awk '{print $2}' | uniq)"
	if [ "$majorversion" ] && [ "$(echo "$majorversion" | wc -l)" = 1 ]; then
		echo "$majorversion"
	else
		return 1
	fi
}
function batch_check_fatal {
	#Prints batch code which stops the install script if the previous command failed
	#$1 is the name of the step, which must not contain parentheses
	#The status file is how Linux finds out what happened. No goto is used here because labels are unreliable in batch files with Unix line endings
	cat <<EOF
if %errorlevel% neq 0 (
	echo Error: $1 failed with exit code %errorlevel%
	> L:\status.txt echo FAILED $1
	exit /b 1
)
EOF
}
function batch_check_warning {
	#Prints batch code which records a failed step, but lets the install script keep going
	#This is for steps that Windows can boot without
	cat <<EOF
if %errorlevel% neq 0 (
	echo Warning: $1 failed with exit code %errorlevel%
	>> L:\warnings.txt echo $1
)
EOF
}
function batch_command_fatal {
	#Prints a batch command, followed by code which stops the install script if that command fails
	#$1 is the name of the step, $2 is the command
	printf '%s\n' "$2"
	batch_check_fatal "$1"
}
function check_reqs {
	if [ -z "$1" ]; then
		#No array was specified
		return 0
	fi
	#Otherwise we begin going through the items of the array
	for i in "${@}"; do
		if ! type "$i" 1>/dev/null 2>/dev/null; then
			#A requirement is missing
			echo "Missing requirement: $i" 1>&2
			#Next we set a local boolian variable if requirements are missing
			local missingreqs=1
		fi
	done
	if [ "$missingreqs" = "1" ]; then
		#Error out
		echo "Error: Some requirements are missing" 1>&2
		exit 1
	fi
}
function cleanup {
	if [ "$logloop" ]; then
		losetup -d "$logloop"
	fi
	if [ -z "$tempdir" ]; then
		return
	else
		umount -q $tempdir/{iso,log,wim,windows,winre}
		rm -rf "$tempdir"
	fi
}
function contains_wim {
	#Ensure that the ISO file contains an install.wim file
	if [ -f "$tempdir/iso/sources/install.wim" ]; then
		wimpath="$tempdir/iso/sources/install.wim"
		#ISO contains an install.wim
		return 0
	elif [ -f "$tempdir/iso/sources/install2.wim" ]; then
		wimpath="$tempdir/iso/sources/install2.wim"
		#ISO contains an install2.wim
		return 0
	else
		#Couldn't find install.wim, so return 1
		return 1
	#I don't look for install.esd files on purpose
	fi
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
function copy_drivers {
	is_blk "$datapart"
	if type rsync 1>/dev/null 2>/dev/null; then
		local cpcommand="rsync -r --human-readable --progress"
	else
		local cpcommand="cp -rv"
	fi
	if [ -z "$1" ]; then
		echo "Error: You must specify the driver path" 1>&2
		return 1
	elif [ ! -e "$1" ]; then
		echo "Error: $1: No such file or directory" 1>&2
		return 1
	elif [ -f "$1" ]; then
		echo "Error: $1: Not a directory" 1>&2
		return 1
	fi
	#We copy drivers to the Windows partition so it can easily see them
	mount --mkdir "$datapart" "$tempdir/windows" || exit 1
	mkdir -p "$tempdir/windows/drivers"
	#The trailing /. copies the folder's contents with both rsync and cp, so the layout is the same either way
	$cpcommand "$1/." "$tempdir/windows/drivers/" || return 1
	umount "$tempdir/windows" || exit 1
}
function copy_winre {
	#First we detect if rsync is installed. It will show progress
	is_blk "$winrepart"
	if type rsync 1>/dev/null 2>/dev/null; then
		local cpcommand="rsync --human-readable --progress"
	else
		local cpcommand="cp"
	fi
	#First mount the WIM image and the selected index
	wimmount "$wimpath" "$image" "$tempdir/wim"
	#Next we mount the recovery partition
	mount "$winrepart" "$tempdir/winre"
	#Make a few nested directories
	mkdir -p "$tempdir/winre/Recovery/WindowsRE"
	#Now we copy the recovery image into the WindowsRE directory
	$cpcommand "$winre" "$tempdir/winre/Recovery/WindowsRE/"
	wimunmount "$tempdir/wim"
	umount "$tempdir/winre"
}
function create_menu {
	#$1 is assumed to be the path of the text file containing menu options
	#Check if $1 is defined
	if [ -z "$1" ]; then
		echo "Error: no text file defined" 1>&2
		return 1
	#Check if the text file really exists
	elif [ ! -f "$1" ]; then
		echo "Error: $1: No such file or directory" 1>&2
		return 1
	fi
	#Check if temp directory exists
	if [ -z "$tempdir" ]; then
		local tempdir=$(mktemp -d)
	fi
	#Get the number of lines in the file
	#each line will be presented as an option to the user
	local end=$(cat "$1" | wc -l)
	#Define menu title
	if [ "$2" ]; then
		echo "$2" >$tempdir/menulist
	else
		echo "Please select an option" >$tempdir/menulist
	fi
	#parse options
	for i in $(seq 1 $end); do
		echo "$i. $(sed -n "${i}p" "$1")" >>$tempdir/menulist
	done
	#Display menu options to the user
	cat $tempdir/menulist 1>&2
	#Determine how to take user input
	#A menu with more than 10 options will require the user to press enter after typing in the
	#number corisponding to the option
	if [ "$end" -lt 10 ]; then
		echo "enter a number" 1>&2
	else
		echo "Enter a number, then press enter" 1>&2
	fi
	#Take input from user
	while true; do
		if [ "$end" -lt 10 ]; then
			read -sn 1 char #For menus with less than 10 options
			clear 1>&2
			sleep 0.2
							else
			read -e char #For menus that have more than 10 options
			clear 1>&2
			sleep 0.2
								fi
		#Check if input is a valid option
		for i in $(seq 1 $end); do
			if [ "$char" = "$i" ]; then
				#Save option and menu item name to shell variable
				option=$char
				itemname=$(sed -n "${option}p" "$1")
				return
			fi
		done
		#Now we're back to the main loop
		#If the loop has come this far then the user input doesn't match any of the menu options
		#We throw an error and the loop restarts
		if [ $end -ge 10 ]; then
			echo "Error: invalid option. Try again." 1>&2
		fi
		#A menu with less than 10 options will display nothing as the script ignores invalid single digits
		#The screen was cleared after reading input, so the menu has to be redrawn
		cat "$tempdir/menulist" 1>&2
	done
}
function detect_fw {
	#Determine if we are on UEFI or old BIOS by checking if /sys/firmware/efi exists
	if [ -e /sys/firmware/efi ]; then
		#We're on UEFI
		echo "uefi"
	else
		#We're on BIOS
		echo "bios"
	fi
}
function detect_mct {
	#I don't like the Media Creation Tool.
	#That's why I won't support it in this script!
	#Check if ISO contains an install.esd file
	if [ -f "$tempdir/iso/sources/install.esd" ]; then
		#ISO contains an install.esd file
		return 0
	else
		#ISO does not contain an install.esd file
		return 1
	fi
}
function detect_winre {
	#First mount the WIM image and the selected index
	wimmount "$wimpath" "$image" "$tempdir/wim" || return 2
	#A return value of 2 means failed
	#Next we search for the recovery image in the System32 directory
	#This is a pain because Linux file names are case sensitive and Windows isn't
	local winrepath
	winrepath="$(find "$tempdir/wim/Windows/System32/Recovery" -maxdepth 1 -type f -iname 'winre.wim' -print -quit 2>/dev/null)"
	if [ "$winrepath" ]; then
		echo "$winrepath"
		wimunmount "$tempdir/wim"
		return 0
	else
		wimunmount "$tempdir/wim"
		return 1
	fi
}
function disk_select {
	local i=""
	#Print disks to a file
	lsblk -bdI3,8,65,66,67,68,69,70,71,128,129,130,131,132,133,134,135,179,180,259 -rnoNAME,SIZE -p | numfmt --field=2 --to=si --suffix=B >"$tempdir/disks"
	#Echo the refresh option
	echo "Refresh" >>"$tempdir/disks"
	while [ -z "$i" ]; do
		#Here comes the fun part
		create_menu "$tempdir/disks" "Please Select the Disk where Windows should be installed"
		local i="$(echo "$itemname" | awk '{print $1}')"
		if [ "$itemname" = "Refresh" ]; then
			unset i
			#Print disks to file, overwriting the original
			lsblk -bdI3,8,65,66,67,68,69,70,71,128,129,130,131,132,133,134,135,179,180,259 -rnoNAME,SIZE -p | numfmt --field=2 --to=si --suffix=B >"$tempdir/disks"
			#Echo the refresh option
			echo "Refresh" >>"$tempdir/disks"
			continue
		elif [ "$(lsblk -bdrnoSIZE "$i")" -lt "$minsize" ]; then
			#The disk is too small
			echo "Error: a disk of $(print_in_human_readable_format $minsize) or larger is required for Windows $majorversion" 1>&2
			unset i
			continue
		fi
	done
	#All checks have completed, so we Print the disk to stdout
	disk="$i"
}
function extract_xml {
	wiminfo --extract-xml "$tempdir/wiminfo.xml" "$1"
}
function file_is_iso {
	#Ensure the ISO file selected ends with .iso and not some random ass file extension
	if [[ "$1" == *.iso ]] || [[ "$1" == *.ISO ]]; then
		#File extensionends with .iso
		return 0
	else
		#The file isn't an iso so we return a value of 1
		return 1
	fi
}
function format_boot {
	is_blk "$bootpart"
	mkfs.ntfs -f "$bootpart"
}
function format_efi {
	is_blk "$efipart"
	#Check if the ESP already contains a FAT32 filesystem
	if [ "$(lsblk -nroFSTYPE,FSVER "$efipart")" = "vfat FAT32" ] && [ "$(yes_no "Your EFI System Partition already contains a FAT32 filesystem. Format anyway?")" = "n" ]; then
		#We return a value of 0 if both statements are true
		return 0
	fi
	mkfs.vfat -F32 "$efipart"
}
function format_main {
	is_blk "$datapart"
	mkfs.ntfs -f "$datapart"
}
function format_partitions_bios {
	#The script needs to exit if any of these commands fail
	set -e
	format_boot
	if [ "$datapart" ] && [ "$datapart" != "$bootpart" ]; then
		format_main
	fi
	if [ "$winrepart" ]; then
		format_winre
	fi
}
function format_partitions_uefi {
	#The script needs to exit if any of these commands fail
	set -e
	format_efi
	format_main
	if [ "$winrepart" ]; then
		format_winre
	fi
}
function format_winre {
	is_blk "$winrepart"
	mkfs.ntfs -f "$winrepart"
}
function generate_diskpart_script_bios {
	cat <<EOF
select disk 0
select partition $bootnum
assign letter=S
EOF
	if [ "$bootnum" != "$datanum" ] && [ "$bootpart" != "$datapart" ]; then
		#Assign the letter W to the Windows partition
		cat <<EOF
select partition $datanum
assign letter=W
EOF
	fi
	if [ "$winrepart" ] && [ "$winrenum" ]; then
		#Assign the letter R to the Windows partition
		cat <<EOF
select partition $winrenum
assign letter=R
EOF
	fi
}
function generate_diskpart_script_uefi {
	cat <<EOF
select disk 0
select partition $efinum
assign letter=S
select partition $datanum
assign letter=W
EOF
	if [ "$winrepart" ] && [ "$winrenum" ]; then
		#Assign the letter R to the recovery partition
		cat <<EOF
select partition $winrenum
assign letter=R
EOF
	fi
}
function generate_install_script_bios {
	#This is the function that will set up BCD entries as well as register WindowsRE (if present)
	if [ "$majorversion" = "Vista" ]; then
		#Windows Vista has no bcdboot, so it gets its own install script
		generate_install_script_vista
		return
	fi
	if [ "$bootnum" = "$datanum" ] && [ "$bootpart" = "$datapart" ]; then
		#We set the Windows drive letter as S to avoid code complexity
		local windowsletter=S
	else
		local windowsletter=W
	fi
	cat <<EOF
@echo off
diskpart /s X:\mountparts
$(batch_check_fatal "diskpart")
bcdboot $windowsletter:\Windows /s S:
$(batch_check_fatal "bcdboot")
bootsect /nt60 S: /mbr
$(batch_check_fatal "bootsect")
EOF
	if [ "$drivers" ]; then
		cat <<EOF
dism /add-driver /driver:$windowsletter:\drivers /image:$windowsletter:\ /recurse
$(batch_check_warning "DISM driver installation")
copy X:\windows\Logs\DISM\dism.log L:\dism.log
EOF
	fi
	if [ "$winre" ] && [ "$winrepart" ] && [ "$winrenum" ]; then
		#Register Windows Recovery
		cat <<EOF
$windowsletter:\Windows\System32\Reagentc /Setreimage /Path R:\Recovery\WindowsRE /Target $windowsletter:\Windows
$(batch_check_warning "Reagentc Setreimage")
EOF
	fi
	#This is only reached if every required step succeeded
	cat <<EOF
> L:\status.txt echo SUCCESS
EOF
}
function generate_install_script_uefi {
	#This is the function that will set up BCD entries as well as register WindowsRE (if present)
	cat <<EOF
@echo off
diskpart /s X:\mountparts
$(batch_check_fatal "diskpart")
bcdboot W:\Windows /s S: /f UEFI
$(batch_check_fatal "bcdboot")
EOF
	if [ "$drivers" ]; then
		cat <<EOF
dism /add-driver /driver:W:\drivers /image:W:\ /recurse
$(batch_check_warning "DISM driver installation")
copy X:\windows\Logs\DISM\dism.log L:\dism.log
EOF
	fi
	if [ "$winre" ] && [ "$winrepart" ] && [ "$winrenum" ]; then
		#Register Windows Recovery
		cat <<EOF
W:\Windows\System32\Reagentc /Setreimage /Path R:\Recovery\WindowsRE /Target W:\Windows
$(batch_check_warning "Reagentc Setreimage")
EOF
	fi
	#This is only reached if every required step succeeded
	cat <<EOF
> L:\status.txt echo SUCCESS
EOF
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
function generate_install_scripts {
	#Make scripts directory
	mkdir -p "$tempdir/scripts"
	if [ "$majorversion" = "Vista" ]; then
		#Vista's PE has no bootsect, so we put the ISO's copy in the root of the PE
		cp "$bootsectexe" "$tempdir/scripts/bootsect.exe" || return 1
		#The BCD store is built from the template in the image being installed, the same as Vista Setup does
		#copy_boot_files copies it into place, and generate_install_script_vista reads it to find the leftover entries
		mkdir -p "$tempdir/bcdtemplate"
		WIMLIB_IMAGEX_IGNORE_CASE=1 wimlib-imagex extract "$wimpath" "$image" /Windows/System32/config/BCD-Template --dest-dir="$tempdir/bcdtemplate" --no-acls >/dev/null || return 1
		[ -f "$tempdir/bcdtemplate/BCD-Template" ] || return 1
	fi
	generate_logmount_script >"$tempdir/scripts/logmount"
	#Now for the log script itself
	generate_log_script >"$tempdir/scripts/logoutput.bat"
	#Next we generate the actual install scripts
	generate_diskpart_script_$fw >"$tempdir/scripts/mountparts"
	generate_install_script_$fw >"$tempdir/scripts/install.bat"
}
function generate_log_script {
	cat <<EOF
@echo off
setlocal
diskpart /s X:\logmount > NUL 2>&1
cmd /v:off /c "call X:\install.bat" >> L:\log.txt 2>&1
wpeutil shutdown
EOF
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
function generate_logmount_script {
	cat <<EOF
select disk 1
select partition 1
assign letter=L
EOF
}
function generate_sfdisk_script_bios {
	is_blk "$1"
	local total="$(total_sectors "$1")"
	#We get the last usable sector by subtracting 1
	local last="$(($total - 1))"
	#Now we align that value to the nearest one MiB boundary
	local alignedend="$(align_down "$last" "$1")"
	local used="$(alignment_value "$1")"
	#Print the script header
	cat <<EOF
label: dos
device: $1
unit: sectors
EOF
	#Removable media and Windows Vista use a single partition, which is also what Vista Setup creates
	if is_removable $1 || [ "$majorversion" = "Vista" ]; then
		local datastart=$used
		#Now we calculate the size of the data partition by subtracting the aligned start of the disk from the aligned end
		local datasize="$(align_down $(($alignedend - $datastart)) "$1")"
		cat <<EOF
start=$datastart, size=$datasize, type=7, bootable
EOF
		#We stop here, as we only need 1 partition
		return
	fi
	#If the disk is not removable
	#We calculate the geometry of the disk partitions, even before we generate the sfdisk script
	local used="$(alignment_value "$1")"
	#This is the start of our system partition
	local systemstart=$used
	#The size of our system partition is 350 MiB, the same size Windows 8 Setup uses, as Windows may try to place WinRE here
	local systemsize="$(align_down $(size_to_sectors 367001600 "$1") "$1")"
	#We add that to the used space
	local used=$(($used + $systemsize))
	#This is also the data partition start
	local datastart=$used
	if [ "$winre" ]; then
		#Before we can calculate the data partition size, we must calculate the recovery partition start and size
		local winresize="$(align_down $(size_to_sectors 650000000 "$1") "$1")"
		#Now we use this data to calculate the start of the recovery partition
		local winrestart="$(align_up $(($alignedend - $winresize)) "$1")"
		#Now we subtract the data partition start from the start of the recovery partition to get the data partition's size
		local datasize="$(align_down $(($winrestart - $datastart)) "$1")"
	else
		#There is no recovery partition, so the data partition takes up the rest of the disk
		local datasize="$(align_down $(($alignedend - $datastart)) "$1")"
	fi
	#Now we print the script to stdout
	cat <<EOF
start=$systemstart, size=$systemsize, type=7, bootable
start=$datastart, size=$datasize, type=7
EOF
	if [ "$winre" ]; then
		cat <<EOF
start=$winrestart, size=$winresize, type=27
EOF
	fi
	return 0
}
function generate_sfdisk_script_uefi {
	#This function is going to be even more of a nightmare
	is_blk "$1"
	local total="$(total_sectors "$1")"
	#The GPT header lives in the last 33 usable sectors on disk
	#As such, we get the last sector that can be used for partitioning by subtracting 34 from the total number of sectors
	local last="$(($total - 34))"
	#Now we align that value to the nearest one MiB boundary
	local alignedend="$(align_down "$last" "$1")"
	#Our used space starts at the 1 MiB boundary
	local used="$(alignment_value "$1")"
	#The ESP starts at the 1 MiB boundary, so we set it equal to the used space
	local efistart=$used
	local efisize="$(align_down $(size_to_sectors 300000000 "$1") "$1")"
	#We add that to the used space
	used=$(($used + $efisize))
	#Now for the system reserved partition
	local msrstart=$used
	local msrsize="$(align_down $(size_to_sectors 16000000 "$1") "$1")"
	#Just like before, we add that value to the already used space
	used=$(($used + $msrsize))
	#This is also the main data partition start
	local datastart=$used
	if [ -z "$winre" ]; then
		#The size of the data partition takes up the rest of the disk, as there is no recovery
		#We subtract the data partition start from the aligned end of the disk to get its size
		local datasize="$(align_down $(($alignedend - $datastart)) "$1")"
	else
		#We have a recovery image, so we calculate the recovery partition size
		local winresize="$(align_down $(size_to_sectors 650000000 "$1") "$1")"
		#Now we use this data to calculate the start of the recovery partition
		local winrestart="$(align_up $(($alignedend - $winresize)) "$1")"
		#Now we subtract the data partition start from the start of the recovery partition to get the data partition's size
		local datasize="$(align_down $(($winrestart - $datastart)) "$1")"
	fi
	#Begin to print the script to stdout
	cat <<EOF
label: gpt
device: $1
unit: sectors
start=$efistart, size=$efisize, type=uefi, name="EFI system partition"
start=$msrstart, size=$msrsize, type=E3C9E316-0B5C-4DB8-817D-F92DF00215AE, name="Microsoft reserved"
start=$datastart, size=$datasize, type=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7, name="Microsoft basic data"
EOF
	if [ "$winre" ]; then
		cat <<EOF
start=$winrestart, size=$winresize, type=DE94BBA4-06D1-4D40-A16A-BFD50179D6AC, uuid=06FA0E52-4F8C-480A-BF8C-EE24B612F689, name="Windows RE", attrs="RequiredPartition,GUID:63"
EOF
	fi
	return 0
}
function get_version {
	if [ "$1" ]; then
		#The version was passed to the function as an argument
		echo "$1" | awk '{print $2}'
	else
		#No arguments were passed, so run the autodetect_windows_version function
		autodetect_windows_version
	fi
}
function image_select {
	#First we save all of the image names to a file
	xmlstarlet sel -t -m '/WIM/IMAGE' -v 'NAME' -n "$tempdir/wiminfo.xml" >"$tempdir/images"
	local index_count="$(cat "$tempdir/images" | wc -l)"
	if [ "$index_count" -gt 1 ]; then
		create_menu "$tempdir/images" "Select the Windows edition to install"
		local image="$option"
	else
		local image=1
	fi
	echo "Selected edition: $(sed -n "${image}p" "$tempdir/images")" 1>&2
	echo $image
}
function is_blk {
	if [ -z "$1" ] || ! lsblk -nroNAME -p | grep -qw "$1"; then
		echo "Error: $1: Not a block device" 1>&2
		exit 1
	fi
}
function is_mounted {
	#$1 is assumed to be the disk
	#First wait for udev to gather information about disks
	udevadm settle
	#Next we check if the disk is a block device
	is_blk "$1"
	#Next we check if disk is mounted
	if [ "$(lsblk -nroMOUNTPOINT "$1" | sed '/^$/d' | wc -l)" -gt 0 ]; then
		#Disk is mounted
		true
	else
		#Disk is not mounted
		false
	fi
}
function is_removable {
	is_blk "$1"
	local rm hotplug tran
	rm="$(lsblk -dnroRM "$1")"
	hotplug="$(lsblk -dnroHOTPLUG "$1")"
	tran="$(lsblk -dnroTRAN "$1")"
	# Portable installs should include classic removable media as well as hotplugged USB disks.
	if [ "$rm" = "1" ] || [ "$hotplug" = "1" ] || [ "$tran" = "usb" ]; then
		return 0
	fi
	return 1
}
function iso_mount {
	mount --mkdir -r "$iso" "$tempdir/iso"
}
function iso_select {
	while [ -z "$iso" ]; do
		#Prompt the user for the ISO file path
		echo "Please enter the path of the ISO file to install" 1>&2
		read -e iso
		clear 1>&2
		sleep 0.2
							#Checks
		if [ -z "$iso" ]; then
			#User didn't input anything
			echo "Error: you didn't input anything. Try again." 1>&2
			#Unset ISO so the loop will restart
			unset iso
		elif [ -d "$iso" ]; then
			#Path is a directory and not a file
			echo "Error: $iso: Is a directory" 1>&2
			unset iso
		elif [ ! -f "$iso" ]; then
			#The user typed input, but the path is invalid
			echo "Error: $iso: No such file or directory" 1>&2
			#Again we unset the iso variable
			unset iso
		elif ! file_is_iso "$iso"; then
			echo "Error: $iso: Not an ISO file" 1>&2
			#Once again we unset the iso variable
			unset iso
		fi
		#If the loop has come this far then the file exists and is an ISO
	done
	#Relative paths are accepted when typing the ISO path, but we use realpath when printing it to SDTout to avoid errors
	iso="$(realpath "$iso")"
	echo $iso
}
function iso_umount {
	umount -q "$tempdir/iso"
}
function make_log_img {
	#Generate and format a small FAT32 image, which will be used to capture the Windows PE output
	#Create the image
	truncate -s 64m "$tempdir/log.img"
	#Parttition it with sfdisk
	sfdisk -q "$tempdir/log.img" <<EOF
label: dos
type=0b
EOF
	#Set it up as a loop device
	losetup -fP "$tempdir/log.img" || return 1
	logloop="$(losetup -lnONAME,BACK-FILE | awk -v imagepath="$tempdir/log.img" '$2==imagepath {print $1}')"
	#Wait for the partition's device node to appear before formatting it
	udevadm settle || sleep 1
	#We're not done yet, we still have to format the virtual disk as FAT32
	mkfs.vfat -F32 "${logloop}p1"
}
function min_size {
	#Loop through the array elements
	for i in "${!supported_versions[@]}"; do
		if [ "${supported_versions[$i]}" = "$1" ]; then
			#Found version, so we print its size to STDout
			echo "${size[$i]}"
			return
		fi
	done
	#If nothing is found we print nothing and return 1
	return 1
}
function partition {
	#$1 is assumed to be the disk
	#$2 is the path to the sfdisk layout file
	#Check that both arguments were passed to the function
	if [ -z "$1" ] || [ -z "$2" ]; then
		echo "Error: invalid usage" 1>&2
		return 1
	elif [ ! -f "$2" ]; then
		#Disk layout can't be found, so we return a code of 1
		echo "Error: $2: No such file or directory" 1>&2
		return 1
	fi
	is_blk "$1"
	#Wipe filesystem signatures on the disk
	#Repartition disk
	sfdisk --wipe always -q "$1" <"$2"
}
function part_table {
	is_blk "$1"
	#Prints the disk partition table type
	lsblk -dnroPTTYPE "$1"
}
function print_in_human_readable_format {
	numfmt --to=si --suffix=B --format '%1f' "$1"
}
function read_log {
	is_blk "$logloop"
	#Returns 0 if the install succeeded, 2 if it succeeded with warnings, and 1 if it failed
	mount --mkdir "${logloop}p1" "$tempdir/log" || return 1
	local result=1 status=""
	if [ -f "$tempdir/log/log.txt" ]; then
		cat "$tempdir/log/log.txt"
	else
		echo "Error: $tempdir/log/log.txt: No such file or directory" 1>&2
	fi
	if [ -f "$tempdir/log/dism.log" ]; then
		#We copy the DISM log to /var/log/wininstall/dism.log
		mkdir -p /var/log/wininstall
		cp "$tempdir/log/dism.log" "/var/log/wininstall/"
		echo "The windows DISM log can be found at: /var/log/wininstall/dism.log"
	fi
	#Windows writes its files with CRLF line endings, so the carriage returns have to go
	if [ -f "$tempdir/log/status.txt" ]; then
		status="$(tr -d '\r' <"$tempdir/log/status.txt")"
	fi
	case "$status" in
	SUCCESS)
		result=0
		;;
	"FAILED "*)
		echo "Error: Windows PE step failed: ${status#FAILED }" 1>&2
		;;
	*)
		#The install script never reached the end, for example because Windows PE crashed
		echo "Error: Windows PE did not report a result" 1>&2
		;;
	esac
	if [ -f "$tempdir/log/warnings.txt" ]; then
		echo "Warning: the following optional steps failed:" 1>&2
		tr -d '\r' <"$tempdir/log/warnings.txt" | sed 's/^/  /' 1>&2
		if [ "$result" = 0 ]; then
			result=2
		fi
	fi
	umount "$tempdir/log"
	return "$result"
}
function root_check {
	#Check if running as root
	if [ "$(id -u)" != "0" ]; then
		#We're not running as root, so rerun script using sudo
		sudo "$0" "$@"
		exit
	fi
}
function size_to_sectors {
	#$1 is assumed to be the size
	#$2 is assumed to be the disk
	is_blk "$2"
	echo $(($1 / $(cat /sys/block/$(basename $2)/queue/hw_sector_size)))
}
function supported_windows_version {
	#Check if the Windows version being installed is Windows Vista or higher
	#The major version must be passed as an argument
	#Because bash doesn't support decimal values we have to explisitely check for Vista and Windows 8.1 to
	#avoid errors in the following conditional statement
	if [ "$1" = "Vista" ] || [ "$1" = "8.1" ] || { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 7 ]; }; then
		#Version is supported
		true
	else
		#Version can't be recognized
		#This should never execute when using a genuine windows ISO
		echo "Warning: Unrecognized Windows version" 1>&2
		false
	fi
}
function total_sectors {
	is_blk "$1"
	local sectorsize
	sectorsize="$(cat "/sys/block/$(basename "$1")/queue/hw_sector_size")"
	#/sys/block/*/size is always in 512 byte units, so convert it to the disk's logical sectors
	echo "$(($(cat "/sys/block/$(basename "$1")/size") * 512 / sectorsize))"
}
function umount_disk {
	is_blk "$1"
	if is_mounted "$1"; then
		#Try to unmount the disk
		umount -Aq ${1}*
		#Now check again to see if disk is mounted
		if is_mounted "$1"; then
			#Unmounting obviously failed, so now we return an error
			return 1
		fi
		return 0
	fi
}
function verify_partitions_bios {
	udevadm settle || sleep 1
	#Check to make sure $1 is actually a disk
	is_blk "$1"
	#Check that the disk is in DOS format
	if [ "$(part_table "$1")" != "dos" ]; then
		echo "Error: $1: Disk partition table is not DOS" 1>&2
		return 1
	fi
	#Get an array containing the disk partitions
	mapfile -t parts < <(lsblk -brnoPARTN,NAME,SIZE,TYPE,PARTTYPE,PARTFLAGS -p "$1" | awk '$4=="part"')
	#Parse the partition array
	for i in "${parts[@]}"; do
		#Get the partition type
		local type="$(echo "$i" | awk '{print $5}')"
		case "$type" in
		#Check for boot partition
		"0x7")
			if [ "$(echo "$i" | awk '{print $6}')" = "0x80" ]; then
				#Partition is a boot partition
				local bootparts+=("$i")
			else
				#Partition is a data partition
				local dataparts+=("$i")
			fi
			;;
		#Detect WinrePartition
		"0x27")
			local winreparts+=("$i")
			;;
		esac
	done
	#Now we need to check that the user didn't mess up the partitions
	if [ "${#bootparts[@]}" -gt 1 ]; then
		#There is more than 1 active partition
		echo "Error: Only 1 partition can be set as active" 1>&2
		return 1
	elif [ "${#bootparts[@]}" = 0 ]; then
		echo "Error: Disk does not contain a boot partition" 1>&2
		return 1
	else
		bootpart="$(echo "${bootparts[0]}" | awk '{print $2}')"
		bootnum="$(echo "${bootparts[0]}" | awk '{print $1}')"
	fi
	if [ "${#dataparts[@]}" -gt 1 ]; then
		#There is more than 1 data partition, so we have to prompt the user to select which one they want
		
		echo "Your main Windows partition could not be detected automatically" 1>&2
		#Dump partition path and sizes to a file
		: >"$tempdir/dataparts"
		for i in "${dataparts[@]}"; do
			echo "$i" | awk '{print $2, $3}' | numfmt --field=2 --to=si --suffix=B >>"$tempdir/dataparts"
		done
		create_menu "$tempdir/dataparts" "Select Your Main Windows Partition" 1>&2
		#Now we get the device path and number for the datapartition
		datapart="$(echo "$itemname" | awk '{print $1}')"
		datanum="$(echo "${dataparts[$(($option - 1))]}" | awk '{print $1}')"
	else
		datapart="$(echo "${dataparts[0]}" | awk '{print $2}')"
		datanum="$(echo "${dataparts[0]}" | awk '{print $1}')"
	fi
	if [ "${#winreparts[@]}" -gt 1 ]; then
		#There is more than 1 recovery partition, so we have to prompt the user to select which one they want
		
		echo "Your recovery partition could not be detected automatically" 1>&2
		#Dump partition path and sizes to a file
		: >"$tempdir/winreparts"
		for i in "${winreparts[@]}"; do
			echo "$i" | awk '{print $2, $3}' | numfmt --field=2 --to=si --suffix=B >>"$tempdir/winreparts"
		done
		create_menu "$tempdir/winreparts" "Select Your Recovery Partition"
		#Now we get the device path and number for the recovery partition
		winrepart="$(echo "$itemname" | awk '{print $1}')"
		winrenum="$(echo "${winreparts[$(($option - 1))]}" | awk '{print $1}')"
	else
		winrepart="$(echo "${winreparts[0]}" | awk '{print $2}')"
		winrenum="$(echo "${winreparts[0]}" | awk '{print $1}')"
	fi
	#We set the data partition variable equal to the boot partition if no data partition was found
	if { is_removable "$1" || [ "$majorversion" = "Vista" ]; } && [ -z "$datapart" ] && [ -z "$datanum" ]; then
		datanum="$bootnum"
		datapart="$bootpart"
	fi
	cat <<EOF
MBR has been verified:
Boot partition number: $bootnum
Boot partition path: $bootpart
EOF
	if [ "$datanum" ] && [ "$datapart" ]; then
		cat <<EOF
Data partition number: $datanum
Data partition path: $datapart
EOF
	fi
	if [ "$winrenum" ] && [ "$winrepart" ]; then
		cat <<EOF
Recovery partition number: $winrenum
Recovery partition path: $winrepart
EOF
	fi
}
function verify_partitions_uefi {
	udevadm settle || sleep 1
	#Check to make sure $1 is actually a disk
	is_blk "$1"
	#Check that the disk is in GPT format
	if [ "$(part_table "$1")" != "gpt" ]; then
		echo "Error: $1: Disk partition table is not GPT" 1>&2
		return 1
	fi
	#Get an array containing the disk partitions
	mapfile -t parts < <(lsblk -brnoPARTN,NAME,SIZE,TYPE,PARTTYPE -p "$1" | awk '$4=="part"')
	#Parse the partition array
	for i in "${parts[@]}"; do
		#Get the guid of the partition
		local guid="$(echo "$i" | awk '{print $5}')"
		case "$guid" in
		#Check for ESP
		"c12a7328-f81f-11d2-ba4b-00a0c93ec93b")
			local efiparts+=("$i")
			;;
		#Check for MSR
		"e3c9e316-0b5c-4db8-817d-f92df00215ae")
			local msrparts+=("$i")
			;;
		#Check for data partition
		"ebd0a0a2-b9e5-4433-87c0-68b6b72699c7")
			local dataparts+=("$i")
			;;
		#Detect WinrePartition
		"de94bba4-06d1-4d40-a16a-bfd50179d6ac")
			local winreparts+=("$i")
			;;
		esac
	done
	#Now we need to check that the user didn't mess up the partitions
	if [ "${#efiparts[@]}" -gt 1 ]; then
		#There is more than 1 EFI partition
		echo "Error: Only one EFI System Partition is allowed per disk" 1>&2
		return 1
	elif [ "${#efiparts[@]}" = 0 ]; then
		echo "Error: Disk does not contain an EFI System Partition" 1>&2
		return 1
	else
		efipart="$(echo "${efiparts[0]}" | awk '{print $2}')"
		efinum="$(echo "${efiparts[0]}" | awk '{print $1}')"
	fi
	#Now we check for MSR
	if [ "${#msrparts[@]}" -gt 1 ]; then
		#There is more than 1 MSR partition
		echo "Error: Only one Microsoft reserved Partition is allowed per disk" 1>&2
		return 1
	elif [ "${#msrparts[@]}" = 0 ]; then
		echo "Error: Disk does not contain a Microsoft system reserved partition" 1>&2
		return 1
	else
		msrpart="$(echo "${msrparts[0]}" | awk '{print $2}')"
		msrnum="$(echo "${msrparts[0]}" | awk '{print $1}')"
	fi
	if [ "${#dataparts[@]}" -gt 1 ]; then
		#There is more than 1 data partition, so we have to prompt the user to select which one they want
		
		echo "Your main Windows partition could not be detected automatically" 1>&2
		#Dump partition path and sizes to a file
		: >"$tempdir/dataparts"
		for i in "${dataparts[@]}"; do
			echo "$i" | awk '{print $2, $3}' | numfmt --field=2 --to=si --suffix=B >>"$tempdir/dataparts"
		done
		create_menu "$tempdir/dataparts" "Select Your Main Windows Partition" 1>&2
		#Now we get the device path and number for the datapartition
		datapart="$(echo "$itemname" | awk '{print $1}')"
		datanum="$(echo "${dataparts[$(($option - 1))]}" | awk '{print $1}')"
	elif [ "${#dataparts[@]}" = 0 ]; then
		echo "Error: Disk does not contain a main data partition" 1>&2
		return 1
	else
		datapart="$(echo "${dataparts[0]}" | awk '{print $2}')"
		datanum="$(echo "${dataparts[0]}" | awk '{print $1}')"
	fi
	if [ "${#winreparts[@]}" -gt 1 ]; then
		#There is more than 1 recovery partition, so we have to prompt the user to select which one they want
		
		echo "Your recovery partition could not be detected automatically" 1>&2
		#Dump partition path and sizes to a file
		: >"$tempdir/winreparts"
		for i in "${winreparts[@]}"; do
			echo "$i" | awk '{print $2, $3}' | numfmt --field=2 --to=si --suffix=B >>"$tempdir/winreparts"
		done
		create_menu "$tempdir/winreparts" "Select Your Recovery Partition"
		#Now we get the device path and number for the recovery partition
		winrepart="$(echo "$itemname" | awk '{print $1}')"
		winrenum="$(echo "${winreparts[$(($option - 1))]}" | awk '{print $1}')"
	else
		winrepart="$(echo "${winreparts[0]}" | awk '{print $2}')"
		winrenum="$(echo "${winreparts[0]}" | awk '{print $1}')"
	fi
	cat <<EOF
GPT has been verified:
EFI System partition number: $efinum
EFI System partition path: $efipart
Microsoft reserved partition number: $msrnum
Microsoft reserved partition path: $msrpart
Data partition number: $datanum
Data partition path: $datapart
EOF
	if [ "$winrenum" ] && [ "$winrepart" ]; then
		cat <<EOF
Recovery partition number: $winrenum
Recovery partition path: $winrepart
EOF
	fi
}
function write_mbr_bootcode {
	#Writes syslinux's MBR boot code to the disk, which starts the active partition's boot sector
	#Only the first 440 bytes are written, so the disk signature and partition table are left alone
	is_blk "$1"
	dd if="$syslinuxmbr" of="$1" bs=440 count=1 conv=notrunc status=none && sync
}
function yes_no {
	#Print the prompt
	echo "$1 (y/n)" 1>&2
	while [ -z "$yn" ]; do
		#Read user input
		read -esn 1 yn
		clear 1>&2
		sleep 0.2
						case "$yn" in
		[yY])
			echo y
			;;
		[nN])
			echo n
			;;
		*)
			unset yn
			#The screen was cleared after reading input, so the prompt has to be printed again
			echo "$1 (y/n)" 1>&2
			continue
			;;
		esac
	done
}
#We first do some initialization
#Trap the EXIT signal so that the cleanup function runs first
trap cleanup EXIT
#Make sure we're running as root
root_check "$@"
#Ensure that all requirements exist
#This happens after root_check so that it only runs once, and sees root's PATH
reqs=("awk" "losetup" "lsblk" "mkfs.ntfs" "mkfs.vfat" "mkisofs" "mkwinpeimg" "ntfs-3g" "numfmt" "qemu-system-x86_64" "sfdisk" "udevadm" "wimapply" "wiminfo" "wimlib-imagex" "wimmount" "wimunmount" "xmlstarlet")
check_reqs "${reqs[@]}"
#Create temp directory
tempdir=$(mktemp -d)
#Make some directories
mkdir -p $tempdir/{iso,log,scripts,winre,wim,windows}
#Detect firmware
fw=$(detect_fw)
#Store supported Windows versions in an array
supported_versions=("Vista" "7" "8" "8.1" "10" "11")
#And the minimum disk requirements for each OS
size=("20000000000" "20000000000" "20000000000" "20000000000" "32000000000" "64000000000")
#Call ISO select, which prompts the user to select a Windows ISO.

iso="$(iso_select)"
#Mount the selected ISO and exit if it fails
if ! iso_mount; then
	echo "Error: Could not mount ISO image" 1>&2
	exit 1
fi
#Now we detect if the ISO was made with Microsoft's Media Creation Tool
if detect_mct; then
	#Error out, because MCT sucks!
	echo "Error: ISOs containing an install.esd file, such as those created with Microsoft's Media Creation Tool, are not supported" 1>&2
	exit 1
#Also check if ISO contains an install.wim file
elif ! contains_wim; then
	echo "Error: ISO does not contain an install.wim file" 1>&2
	exit 1
fi
#Now we need to extract the WIM XML and parse it
extract_xml "$wimpath"
#Next we run the get_version function to detect the Windows version we're dealing with
majorversion=$(get_version)
#Check if version is supported
if ! supported_windows_version "$majorversion"; then
	exit 1
fi
#print the Windows version to the terminal
if [ "$majorversion" ]; then
	
	echo "Windows $majorversion detected."
fi
if { [ "$majorversion" = "Vista" ] || [ "$majorversion" = "7" ]; } && [ "$fw" != "bios" ]; then
	echo "Warning: Installing Windows $majorversion on UEFI firmware is unsupported, reverting to BIOS" 1>&2
	fw="bios"
	read -t 1
fi
if [ "$majorversion" = "Vista" ]; then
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
fi
#Get the minimum required space for this Windows version
minsize=$(min_size "$majorversion")
if [ -z "$minsize" ]; then
	echo "Error: Could not determine the minimum disk size for Windows $majorversion" 1>&2
	exit 1
fi
#Select the WIM image to be installed
image=$(image_select)
#Prompt the user whether to install drivers
case "$(yes_no "Install additional drivers?")" in
y)
	drivers="$(ask_driver_dir)"
	;;
n)
	echo "Not installing additional drivers." 1>&2
	;;
esac

#Now we get the target disk
disk_select
#Check to see if the disk is mounted
if is_mounted $disk; then
	
	case "$(yes_no "The disk $disk is currently mounted. Attempt to unmount it?")" in
	y)
		echo "Attempting to unmount disk..."
		if ! umount_disk "$disk"; then
			echo "Error: $disk is mounted on the filesystem" 1>&2
			exit 1
		fi
		#Else we just keep right on going like nothing ever happened
		echo "Success"
		;;
	n)
		echo "Not unmounting disk." 1>&2
				echo "Error: $disk is mounted on the filesystem" 1>&2
		exit 1
		;;
	esac
fi
#Get path to Windows Recovery Image if present
#On Windows 7 and 8 we leave recovery alone, as OOBE sets it up from the image in System32\Recovery
#Windows Vista's images don't contain a recovery environment at all
#An empty winre variable means no recovery partition is created and recovery is not registered
if ! is_removable "$disk" && [ "$majorversion" != "Vista" ] && [ "$majorversion" != "7" ] && [ "$majorversion" != "8" ]; then
	winre="$(detect_winre)"
fi
#Now we generate the partition layout based on the firmware
generate_sfdisk_script_$fw "$disk" >"$tempdir/disklayout"

#Warn of the impending disk format
echo "Warning: All data on disk $disk will be lost. Press enter to continue, or control+C to abort." 1>&2
#Wait for the user to press enter
read
clear 1>&2
sleep 0.2
#Wait 5 more seconds, just to be sure
echo "Warning: $disk: Destroying all data in 5 seconds, press control+c to abort" 1>&2
sleep 5

echo "Formatting..." 1>&2
if ! partition "$disk" "$tempdir/disklayout"; then
	echo "Error: Failed to partition $disk" 1>&2
	exit 1
fi
#The verify_partitions_bios and verify_partitions_uefi  functions spit out junk to stdout and stderr.
#It's mainly meant for manual partitioning which I may add later, but we redirect its output to /dev/null when doing automation
if ! verify_partitions_$fw "$disk" &>/dev/null 2>&1; then
	echo "Error: Partition verification failed after repartitioning $disk" 1>&2
	exit 1
fi
if [ "$majorversion" = "Vista" ] && ! write_mbr_bootcode "$disk"; then
	echo "Error: Failed to write MBR boot code to $disk" 1>&2
	exit 1
fi
#Now we generate the diskpart and install scripts
#These scripts will do the following:
#Mount the correct partitions
#Create BCDBoot entries
#Register WinRE (if present)
if ! generate_install_scripts; then
	echo "Error: Failed to generate the Windows PE install scripts" 1>&2
	exit 1
fi
format_partitions_$fw
#The script needs to exit if any of the below commands fail
set -e
#Make Windows PE image
echo "Making Windows PE ISO (required for some steps that Linux cannot do natively)"
mkwinpeimg -s "$tempdir/scripts/logoutput.bat" -W "$tempdir/iso" -O "$tempdir/scripts" -i "$tempdir/winpe.iso"
#Make log image
echo "Making log image (required to see the output from Windows PE)"
make_log_img
if [ "$winre" ]; then
	#We copy the recovery environment
	echo "Copying Windows Recovery Environment..."
	copy_winre
fi
#The next step is to apply the WIM file itself
echo "Applying the Windows image"
wimapply "$wimpath" "$image" "$datapart"
if [ "$majorversion" = "Vista" ]; then
	echo "Copying boot files..."
	copy_boot_files
	echo "Moving Windows from drive D: to drive C:..."
	if ! relocate_vista_image; then
		echo "Error: failed to move Windows to drive C:" 1>&2
		exit 1
	fi
fi
if [ "$drivers" ]; then
	echo "Copying drivers..."
	copy_drivers "$drivers" || echo "Error: some drivers failed to copy" 1>&2
fi
set +e
echo "Running the Windows PE in QEMU to finish install"
if [ -e "/dev/kvm" ]; then
	qemu-system-x86_64 -machine pc,accel=kvm:tcg -cpu host -m 1024 -boot order=d,once=d,menu=off,strict=on -drive file="$tempdir/winpe.iso",if=ide,media=cdrom,readonly=on -drive file="$disk",if=ide,format=raw -drive file="$logloop",if=ide,format=raw -nographic
else
	echo "Warning: Virtualization is not enabled, running QEMU will be very slow" 1>&2
	qemu-system-x86_64 -machine pc,accel=kvm:tcg -m 1024 -boot order=d,once=d,menu=off,strict=on -drive file="$tempdir/winpe.iso",if=ide,media=cdrom,readonly=on -drive file="$disk",if=ide,format=raw -drive file="$logloop",if=ide,format=raw -nographic
fi
#Print the log to stdout which contains the WIndows command lin output
read_log
logresult=$?
#Windows Vista's boot configuration is finished from Linux once the Windows PE has created the boot entries
if [ "$logresult" != 1 ] && [ "$majorversion" = "Vista" ]; then
	echo "Finishing the boot configuration..."
	if ! finish_vista_bcd; then
		echo "Error: failed to finish the Windows Vista boot configuration" 1>&2
		logresult=1
	fi
fi
case "$logresult" in
0)
	echo "Installation completed successfully"
	;;
2)
	echo "Installation completed with warnings"
	;;
*)
	echo "Error: Installation failed" 1>&2
	exit 1
	;;
esac
exit
