#The install path for Windows XP
#Windows XP has no WIM image, so its own Setup installs it, in two parts
#Text mode Setup runs in QEMU and copies Windows to the disk, then GUI mode Setup runs on the computer itself the next time it starts
#Between the two, Linux sets Windows XP up to boot from this computer's disk controller instead of QEMU's
#This file is sourced by wininstall.sh once the Windows version is known. Do not run it on its own.
#See lib/paths/win7.sh for the hook functions. Windows XP has no Windows PE, so it skips the Windows PE hooks and defines path_install instead
xphelper="$libdir/paths/xp.py"
function is_xp_rtm {
	#Returns 0 if the disc is the original release of 32-bit Windows XP, without a service pack
	#Discs with a service pack have a second tag file named after the service pack, such as WIN51IP.SP3
	#The 64-bit edition was based on Windows Server 2003 SP1 and is never the original release
	[ "$xpplatform" = "I386" ] && [ -z "$(find "$tempdir/iso" -mindepth 1 -maxdepth 1 -type f -iname 'WIN51??.SP*' -print -quit)" ]
}
function disk_controller {
	#Prints the PCI address of the controller a disk is attached to, such as 0000:00:1f.2
	#The disk's path in sysfs passes through every PCI device between it and the processor, and the controller is the last one
	local part parts address=""
	IFS=/ read -ra parts <<<"$(readlink -f "/sys/block/$(basename "$1")")"
	for part in "${parts[@]}"; do
		if [[ "$part" =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]]; then
			address="$part"
		fi
	done
	if [ -z "$address" ]; then
		return 1
	fi
	echo "$address"
}
function controller_description {
	#Describes a PCI storage controller by its class, for messages
	case "$(cat "/sys/bus/pci/devices/$1/class")" in
	0x0106*)
		echo "SATA controller in AHCI mode"
		;;
	0x0104*)
		echo "RAID controller"
		;;
	0x0107*)
		echo "SAS controller"
		;;
	*)
		echo "storage controller"
		;;
	esac
}
function controller_id {
	#Prints the hardware ID Windows uses for a PCI device, such as PCI\VEN_8086&DEV_1C03
	printf 'PCI\\VEN_%04X&DEV_%04X' "$(cat "/sys/bus/pci/devices/$1/vendor")" "$(cat "/sys/bus/pci/devices/$1/device")"
}
function ask_storage_driver {
	#Asks for a storage driver for the controller at the PCI address in $1, and sets storageinf to its INF
	#Returns 1 if the user leaves the path empty, which sends them back to the disk menu
	local folder bits="32-bit"
	if [ "$xpplatform" = "AMD64" ]; then
		bits="64-bit"
	fi
	#The disc's platform folder is used to check Windows XP has every file and function the driver uses
	local source
	source="$(find_file "$tempdir/iso" "$xpplatform")" || return 1
	#The driver may already be in the folder of additional drivers
	if [ "$drivers" ] && storageinf="$(python3 "$xphelper" find "$drivers" "$xpplatform" "$1" "$source" 2>/dev/null)"; then
		echo "Using $storageinf" 1>&2
		return 0
	fi
	while true; do
		cat 1>&2 <<EOF
Windows XP has no driver for this disk's $(controller_description "$1"). You'll need to supply a driver from your PC's manufacturer. If you don't have one, search for a Windows XP driver that supports this controller ID: $(controller_id "$1")
Alternatively, if your PC's firmware allows it, you can switch this disk into IDE mode.

Please enter the path to a folder containing a $bits Windows XP driver for this disk. Press enter without typing anything to select a different disk.
EOF
		read -er folder
		clear 1>&2
		sleep 0.2
		if [ -z "$folder" ]; then
			return 1
		elif [ ! -d "$folder" ]; then
			echo "Error: $folder: No such directory" 1>&2
		elif storageinf="$(python3 "$xphelper" find "$(realpath "$folder")" "$xpplatform" "$1" "$source")"; then
			echo "Using $storageinf" 1>&2
			return 0
		fi
	done
}
function write_winnt_sif {
	#Text mode Setup reads WINNT.SIF from the floppy drive, which QEMU makes from this folder
	#It runs text mode by itself and installs to the partition wininstall made, then copies the file to system32\$winnt$.inf for GUI mode Setup
	#The disc's license agreement is skipped, as it can't be accepted without the answer file also automating the rest of text mode
	#If Windows is being set up automatically, GUI mode Setup gets all of its answers too, otherwise it asks its own questions
	local mode="GuiAttended"
	if [ "$unattend" ]; then
		mode="FullUnattended"
	fi
	mkdir -p "$tempdir/floppy"
	{
		cat <<EOF
[Data]
AutoPartition=1
MsDosInitiated="0"
UnattendedInstall="Yes"

[Unattended]
UnattendMode=$mode
OemSkipEula=Yes
OemPreinstall=No
TargetPath=\WINDOWS
Repartition=No
FileSystem=LeaveAlone
WaitForReboot=No
EOF
		if [ "$unattend" ]; then
			xp_answers
		fi
	} | sed 's/$/\r/' >"$tempdir/floppy/WINNT.SIF"
}
function xp_answers {
	#Prints the rest of the answer file, for setting Windows XP up automatically
	#Skipping Windows Welcome skips the screens that create accounts on first start, so the account is made at the end of Setup instead
	#Locale IDs are written in hexadecimal, as in Windows XP's own INTL.INF, and the time zone is Windows XP's index number for it
	#The Administrator account gets the same password as the user's account, and * means no password
	local adminpassword="*"
	if [ "$password" ]; then
		adminpassword="\"$password\""
	fi
	cat <<EOF
UnattendSwitch=Yes

[GuiUnattended]
AdminPassword=$adminpassword
EncryptedAdminPassword=No
OEMSkipRegional=1
OEMSkipWelcome=1
TimeZone=$(printf '%03d' "$xptimezone")

[UserData]
ProductKey="$productkey"
FullName="$fullname"
OrgName=""
ComputerName=$computername

[RegionalSettings]
LanguageGroup=$(xp_language_groups)
SystemLocale=$xplocale
UserLocale=$xplocale
InputLocale=$inputlocale

[Identification]
JoinWorkgroup=WORKGROUP

[Networking]
InstallDefaultComponents=Yes

[SetupParams]
UserExecute="wininstall.cmd"
EOF
}
function write_xp_account_script {
	#Writes the script GUI mode Setup runs when it finishes, which creates the user's account
	#Windows XP's answer file can only set the Administrator account's password, and named accounts are normally made by Windows Welcome, which is skipped
	#The script is in the Windows folder, where Setup finds it by name alone, and it deletes itself and the password Setup leaves in $winnt$.inf when done
	#The Administrators group is named in Windows XP's language, so it's found by its security ID, S-1-5-32-544, which is the same in every language
	#WMI isn't running yet when Setup runs the script, so the groups are read through the account database instead
	#Each step is written to wininstall.log in the Windows folder, without the password, so a failed step can be found afterwards
	local windows signin="False"
	windows="$(find_file "$tempdir/windows" WINDOWS)" || return 1
	if [ "$autologon" ]; then
		signin="True"
	fi
	sed 's/$/\r/' >"$windows/wininstall.vbs" <<EOF || return 1
On Error Resume Next
userName = "$username"
fullName = "$fullname"
password = "$password"
autoLogon = $signin
Set shell = CreateObject("WScript.Shell")
Set files = CreateObject("Scripting.FileSystemObject")
Set logFile = files.OpenTextFile(shell.ExpandEnvironmentStrings("%SystemRoot%\wininstall.log"), 8, True)
Sub Report(stepName)
	If Err.Number = 0 Then
		logFile.WriteLine stepName & ": done"
	Else
		logFile.WriteLine stepName & ": failed with error " & Hex(Err.Number) & ", " & Err.Description
	End If
	Err.Clear
End Sub
computer = CreateObject("WScript.Network").ComputerName
group = ""
Set groups = GetObject("WinNT://" & computer & ",computer")
groups.Filter = Array("group")
For Each found In groups
	sid = found.Get("objectSid")
	hexSid = ""
	For i = 1 To LenB(sid)
		hexSid = hexSid & Right("0" & Hex(AscB(MidB(sid, i, 1))), 2)
	Next
	If hexSid = "01020000000000052000000020020000" Then
		group = found.Name
	End If
Next
If group = "" Then
	group = "Administrators"
	logFile.WriteLine "Find the Administrators group: not found by its ID, using the English name"
	Err.Clear
Else
	Report "Find the Administrators group by its ID, " & group
End If
Set user = GetObject("WinNT://" & computer & ",computer").Create("user", userName)
user.SetPassword password
user.FullName = fullName
user.SetInfo
Report "Create the account " & userName
GetObject("WinNT://" & computer & "/" & group & ",group").Add "WinNT://" & computer & "/" & userName
Report "Add " & userName & " to " & group
If autoLogon Then
	winlogon = "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon\"
	shell.RegWrite winlogon & "DefaultUserName", userName, "REG_SZ"
	shell.RegWrite winlogon & "DefaultDomainName", computer, "REG_SZ"
	shell.RegWrite winlogon & "DefaultPassword", password, "REG_SZ"
	shell.RegWrite winlogon & "AutoAdminLogon", "1", "REG_SZ"
	shell.RegWrite winlogon & "AutoLogonCount", 1, "REG_DWORD"
	'Signing in automatically leaves the password in the registry, and Windows XP leaves automatic sign in turned on, so both are undone after the first sign in
	shell.RegWrite "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce\wininstall1", "reg.exe delete ""HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon"" /v DefaultPassword /f", "REG_SZ"
	shell.RegWrite "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce\wininstall2", "reg.exe add ""HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon"" /v AutoAdminLogon /d 0 /f", "REG_SZ"
	Report "Sign in to " & userName & " automatically once"
End If
logFile.Close
EOF
	sed 's/$/\r/' >"$windows/wininstall.cmd" <<'EOF' || return 1
@echo off
cscript.exe //nologo //b "%SystemRoot%\wininstall.vbs"
del /f /q "%SystemRoot%\wininstall.vbs"
findstr /v /b /i /c:"AdminPassword" "%SystemRoot%\system32\$winnt$.inf" >"%SystemRoot%\winnt.tmp"
move /y "%SystemRoot%\winnt.tmp" "%SystemRoot%\system32\$winnt$.inf" >nul
del /f /q "%~f0"
EOF
}
function run_over_ssh {
	#Returns 0 if wininstall was started from an SSH session, where whoever runs it may not be at the computer
	#sudo clears SSH's variables by default, so if they're gone, the processes that started wininstall are checked for the SSH server
	#Newer versions of OpenSSH run each session in a process named sshd-session instead of sshd
	if [ "$SSH_CONNECTION" ] || [ "$SSH_CLIENT" ] || [ "$SSH_TTY" ]; then
		return 0
	fi
	local pid
	for pid in $(parent_processes); do
		if [[ "$(cat "/proc/$pid/comm" 2>/dev/null)" == sshd* ]]; then
			return 0
		fi
	done
	return 1
}
function extract_xp_music {
	#32-bit Windows XP discs have the music GUI mode Setup plays, title.wma, compressed in a cab named TITLE.WM_
	#It's kept in the temp folder for run_xp_textmode, and nothing is said if it can't be found or extracted
	#It's meant for someone sitting at the computer, so it's skipped over SSH
	[ "$xpplatform" = "I386" ] || return 1
	run_over_ssh && return 1
	local cab sevenzip
	cab="$(find_file "$tempdir/iso" I386/TITLE.WM_)" || return 1
	mkdir -p "$tempdir/music" || return 1
	if type cabextract &>/dev/null; then
		cabextract -q -F title.wma -d "$tempdir/music" "$cab" &>/dev/null
	else
		for sevenzip in 7z 7za 7zz; do
			if type "$sevenzip" &>/dev/null; then
				"$sevenzip" e -y -ssc- -o"$tempdir/music" "$cab" title.wma &>/dev/null
				break
			fi
		done
	fi
	xpmusic="$(find "$tempdir/music" -maxdepth 1 -type f -iname title.wma -print -quit)"
	[ "$xpmusic" ] || return 1
	#The player may run as another user, and the temp folder above it still keeps everyone else out
	chmod a+r "$xpmusic" &>/dev/null
}
function play_xp_music {
	#Plays title.wma on the default audio device while Setup runs, without holding the script up or printing anything
	#The temp folder is only readable by root, so the player reads the file through its standard input, which root opens
	#When run through sudo, the music plays as the user who ran sudo, as their PipeWire or PulseAudio server is the one that can reach the speakers
	#setsid keeps the player away from the terminal QEMU draws on, and makes it the leader of a process group that cleanup kills when the script exits
	[ "$xpmusic" ] || return 1
	local player vars=() user uid="$(id -u)" device="default" usercommand
	if user="$(invoking_user)"; then
		uid="$(id -u "$user")"
	fi
	local runtime="/run/user/$uid"
	if [ "$uid" = "$(id -u)" ] && [ "$XDG_RUNTIME_DIR" ]; then
		runtime="$XDG_RUNTIME_DIR"
	fi
	vars+=(XDG_RUNTIME_DIR="$runtime")
	#Some distributions point ALSA's default device at PipeWire or PulseAudio, which plays nothing when neither is running
	#So without one of their sockets, the music goes straight to dmix, which shares the sound card with anything else playing, like a screen reader
	if [ ! -S "$runtime/pipewire-0" ] && [ ! -S "$runtime/pulse/native" ]; then
		device="plug:dmix"
		#ffplay plays through SDL, which SDL 2 and SDL 3 tell to use ALSA under different names, and both read the ALSA device from AUDIODEV
		vars+=(SDL_AUDIODRIVER=alsa SDL_AUDIO_DRIVER=alsa AUDIODEV="$device")
	fi
	if type ffplay &>/dev/null; then
		player=(ffplay -nodisp -loglevel quiet -loop 0 -i /dev/stdin)
	elif type ffmpeg &>/dev/null; then
		player=(ffmpeg -nostdin -loglevel quiet -stream_loop -1 -i /dev/stdin -f alsa "$device")
	else
		return 1
	fi
	set_user_command
	setsid "${usercommand[@]}" "${vars[@]}" "${player[@]}" <"$xpmusic" &>/dev/null &
	xpmusicpid=$!
	#Some versions of bash print a line when a background job is killed, so the player is taken off bash's list of jobs
	disown "$xpmusicpid" &>/dev/null
}
function xp_textmode_memory {
	#Prints how many MiB of memory QEMU gives text mode Setup, which is half of the memory Linux has available, from 128 to 512 MiB
	#Text mode only copies files, and Windows doesn't keep the amount it saw, so GUI mode Setup and Windows still use all of this computer's memory
	#Older computers may have little memory to spare, and giving QEMU more would only fill Windows' file cache and push Linux into swap
	local available
	available="$(awk '$1 == "MemAvailable:" {print int($2 / 1024 / 2)}' /proc/meminfo)"
	if ! [[ "$available" =~ ^[0-9]+$ ]] || [ "$available" -lt 128 ]; then
		available=128
	elif [ "$available" -gt 512 ]; then
		available=512
	fi
	echo "$available"
}
function run_xp_textmode {
	#Boots the Windows XP disc in QEMU with the target disk and the answer file attached
	#QEMU's curses display shows Setup's text screens in the terminal, and QEMU closes when Setup restarts the computer
	local accel=() cpus=1 memory
	memory="$(xp_textmode_memory)"
	if [ -e "/dev/kvm" ]; then
		accel=(-cpu host)
	else
		echo "Warning: Virtualization is not enabled, running QEMU will be very slow" 1>&2
	fi
	#Text mode chooses the uniprocessor or multiprocessor HAL from the processors it sees, and Windows keeps that HAL
	#So QEMU has to show 2 processors if this computer has more than 1, and 1 if it doesn't
	if [ "$(nproc --all)" -gt 1 ]; then
		cpus=2
	fi
	echo "Running Windows XP Setup in QEMU. Setup will run in unattended mode. Please wait for Setup to complete."
	sleep 3
	play_xp_music
	#Commas in QEMU's options have to be doubled
	#The curses display needs the terminal itself, so it still works if wininstall's output is sent to a file
	qemu-system-x86_64 -machine pc,accel=kvm:tcg "${accel[@]}" -smp "$cpus" -m "$memory" -nic none -boot order=d,menu=off -drive file="${iso//,/,,}",if=ide,media=cdrom,readonly=on -drive file="$disk",if=ide,format=raw -drive if=floppy,format=raw,readonly=on,file="fat:floppy:$tempdir/floppy" -display curses -no-reboot </dev/tty >/dev/tty
	local result=$?
	clear >/dev/tty
	return "$result"
}
function copy_xp_source {
	#GUI mode Setup installs much of Windows from the installation files, and Windows asks for them again when adding components later
	#Users install from an ISO file and may not have a CD to insert, so the files are copied to the disk and kept there
	#The 64-bit edition needs its I386 folder as well, as it holds the files 32-bit programs use
	local folder source
	for folder in "${xpsources[@]}"; do
		source="$(find_file "$tempdir/iso" "$folder")" || return 1
		cp -r "$source" "$tempdir/windows/" || return 1
	done
}
function set_xp_source_path {
	#Text mode records where the installation files are in $winnt$.inf, which GUI mode Setup reads, and it points at the CD
	#\DosDevices\C:\ is drive C:, which text mode gave the Windows partition, so it stays right on the real computer
	#Setup looks in the platform folder below this path, like C:\I386
	local winntinf
	winntinf="$(find_file "$tempdir/windows" 'WINDOWS/system32/$winnt$.inf')" || return 1
	sed -i 's/^\([[:space:]]*sourcepath[[:space:]]*=\).*$/\1 "\\DosDevices\\C:\\"\r/I' "$winntinf" || return 1
	grep -qiF 'sourcepath = "\DosDevices\C:\"' "$winntinf"
}
function expand_xp_driver {
	#Copies a driver from the disc to Windows\system32\drivers, expanding it if the disc has it compressed, like pciide.sy_
	local drivers compressed
	drivers="$(find_file "$tempdir/windows" WINDOWS/system32/drivers)" || return 1
	if find_file "$drivers" "$1" >/dev/null; then
		return 0
	elif compressed="$(find_file "$tempdir/iso" "$xpplatform/$1")"; then
		cp "$compressed" "$drivers/$1"
	elif compressed="$(find_file "$tempdir/iso" "$xpplatform/${1%?}_")"; then
		cabextract -q -d "$drivers" "$compressed"
	else
		return 1
	fi
}
function setup_xp_storage {
	#Windows XP was installed on QEMU's IDE controller, so it has to be told which driver starts this computer's disk controller
	if [ "$storagemode" = "ide" ]; then
		local service txtsetup
		txtsetup="$(find_file "$tempdir/iso" "$xpplatform/TXTSETUP.SIF")" || return 1
		service="$(python3 "$xphelper" ide "$tempdir/windows" "$storageaddress" "$txtsetup")" || return 1
		#Text mode only copies the driver for QEMU's controller, so this computer's may still be on the disc
		expand_xp_driver "$service.sys" || return 1
		echo "Set up Windows XP's $service driver for this computer's disk controller"
	else
		python3 "$xphelper" storage "$tempdir/windows" "$xpplatform" "$storageaddress" "$storageinf"
	fi
}
function install_xp_drivers {
	#Copies the additional drivers, and the storage driver's folder so Windows can finish installing it, and points Windows at them
	local sources=()
	if [ "$drivers" ]; then
		sources+=("$drivers")
	fi
	if [ "$storagemode" = "driver" ]; then
		local storagefolder
		storagefolder="$(dirname "$storageinf")"
		#The storage driver doesn't need copying twice if it came from the additional drivers
		if [ -z "$drivers" ] || [[ "$storagefolder/" != "$drivers/"* ]]; then
			sources+=("$storagefolder")
		fi
	fi
	if [ "${#sources[@]}" = 0 ]; then
		return 0
	fi
	echo "Copying drivers..."
	python3 "$xphelper" drivers "$tempdir/windows" "${sources[@]}"
}
function finish_xp_textmode {
	#Runs with the Windows partition mounted, and returns 0 on success, 2 if it finished with warnings, and 1 if it failed
	if ! find_file "$tempdir/windows" 'WINDOWS/system32/$winnt$.inf' >/dev/null || ! find_file "$tempdir/windows" boot.ini >/dev/null; then
		echo "Error: Windows XP Setup did not finish copying files" 1>&2
		return 1
	fi
	echo "Copying the Windows XP installation files..."
	if ! copy_xp_source; then
		echo "Error: Failed to copy the Windows XP installation files" 1>&2
		return 1
	fi
	if ! set_xp_source_path; then
		echo "Error: Failed to point Windows XP Setup at the installation files" 1>&2
		return 1
	fi
	if ! setup_xp_storage; then
		echo "Error: Failed to set up the driver for this computer's disk controller" 1>&2
		return 1
	fi
	if [ "$unattend" ] && ! write_xp_account_script; then
		echo "Error: Failed to write the script that creates your account" 1>&2
		return 1
	fi
	local result=0
	install_xp_drivers || result=2
	if [ "$result" != 0 ]; then
		echo "Warning: Some drivers could not be copied" 1>&2
	fi
	return "$result"
}
function path_prepare {
	#Windows XP has no UEFI support at all
	if [ "$fw" != "bios" ]; then
		echo "Warning: Installing Windows $majorversion on UEFI firmware is unsupported, reverting to BIOS" 1>&2
		fw="bios"
		read -t 1
	fi
	#Text mode Setup installs to the first partition, and Windows XP keeps its boot files on the same partition
	singlepartition=1
	xpplatform="$(xp_platform)"
	if [ "$xpplatform" = "AMD64" ]; then
		xpsources=("AMD64" "I386")
	else
		xpsources=("I386")
	fi
	#Without a service pack, Windows XP can't reach past the first 128 GiB of a disk, so the partition has to end there
	if is_xp_rtm; then
		partitionlimit=137438953472
	fi
	#Check everything Windows XP needs before any disk is touched
	check_reqs "cabextract" "python3"
	if ! python3 -c 'import hivex' 2>/dev/null; then
		echo "Error: Windows XP requires Python 3 with the hivex module. Please install python3-hivex." 1>&2
		exit 1
	fi
	if ! qemu-system-x86_64 -display help 2>/dev/null | grep -qx curses; then
		echo "Error: Windows XP requires QEMU with the curses display" 1>&2
		exit 1
	fi
	if ! find_file "$tempdir/iso" "$xpplatform/TXTSETUP.SIF" >/dev/null; then
		echo "Error: ISO does not contain $xpplatform/TXTSETUP.SIF, which is required for Windows XP" 1>&2
		exit 1
	fi
	extract_xp_music
}
function path_check_disk {
	#Windows XP can't use removable media or NVMe drives
	check_legacy_disk "$1" || return 1
	local address
	if ! address="$(disk_controller "$1")"; then
		echo "Error: Could not find the controller $1 is attached to" 1>&2
		return 1
	fi
	#Windows XP has drivers for IDE controllers, including SATA controllers in IDE mode, but anything else needs a driver
	storageaddress="$address"
	storageinf=""
	if [[ "$(cat "/sys/bus/pci/devices/$address/class")" == 0x0101* ]]; then
		storagemode="ide"
	else
		storagemode="driver"
		ask_storage_driver "$address" || return 1
	fi
	if [ "$partitionlimit" ] && [ "$(lsblk -bdnoSIZE "$1")" -gt "$partitionlimit" ]; then
		echo "Warning: Windows XP RTM can only use the first 128 GiB of this disk. The Windows partition will be 128 GiB" 1>&2
	fi
}
function path_detect_recovery {
	#Windows XP has no recovery environment
	winre=""
}
function path_after_partition {
	#Windows XP's CD asks for a key press before starting Setup when the disk looks bootable, so the active flag is cleared
	#and any old boot code is removed, which lets the CD start Setup by itself
	#Text mode Setup marks the partition active and writes its own boot code
	if ! sfdisk -q --activate "$disk" - || ! dd if=/dev/zero of="$disk" bs=440 count=1 conv=notrunc status=none; then
		echo "Error: Failed to clear the boot code on $disk" 1>&2
		exit 1
	fi
	sync
	udevadm settle || sleep 1
}
function path_install {
	#Runs text mode Setup, then gets the disk ready for GUI mode Setup on this computer
	#Returns 0 on success, 2 if it finished with warnings, and 1 if it failed
	write_winnt_sif || return 1
	if ! run_xp_textmode; then
		echo "Error: QEMU failed to run Windows XP Setup" 1>&2
		return 1
	fi
	if ! ntfs-3g "$datapart" "$tempdir/windows"; then
		echo "Error: Could not mount the Windows partition" 1>&2
		return 1
	fi
	local result=0
	finish_xp_textmode || result=$?
	umount "$tempdir/windows" || result=1
	if [ "$result" != 1 ]; then
		echo "Windows XP Setup has finished copying files. Restart the computer from $disk to finish Setup."
	fi
	return "$result"
}
