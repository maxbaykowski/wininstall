#Shared helpers used by every part of wininstall
#This file is sourced by wininstall.sh and isn't meant to be run on its own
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
function size_to_sectors {
	#$1 is assumed to be the size
	#$2 is assumed to be the disk
	is_blk "$2"
	echo $(($1 / $(cat /sys/block/$(basename $2)/queue/hw_sector_size)))
}
function total_sectors {
	is_blk "$1"
	local sectorsize
	sectorsize="$(cat "/sys/block/$(basename "$1")/queue/hw_sector_size")"
	#/sys/block/*/size is always in 512 byte units, so convert it to the disk's logical sectors
	echo "$(($(cat "/sys/block/$(basename "$1")/size") * 512 / sectorsize))"
}
function print_in_human_readable_format {
	numfmt --to=si --round=nearest --suffix=B --format '%1f' "$1"
}
function find_file {
	#Prints the path of a file below the folder in $1, matching each part of the path in $2 without case
	#Windows file names aren't case sensitive, but Linux shows them in whatever case they were written in
	local current="$1" part parts match
	IFS=/ read -ra parts <<<"$2"
	for part in "${parts[@]}"; do
		[ "$part" ] || continue
		match="$(find "$current" -mindepth 1 -maxdepth 1 -iname "$part" -print -quit 2>/dev/null)"
		if [ -z "$match" ]; then
			return 1
		fi
		current="$match"
	done
	echo "$current"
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
function root_check {
	#Check if running as root
	if [ "$(id -u)" != "0" ]; then
		#We're not running as root, so rerun script using sudo
		sudo "$0" "$@"
		exit
	fi
}
function parent_processes {
	#Prints the process ID of every process above wininstall, starting with the one that ran it
	#The parent's process ID is the second field after the name in /proc/PID/stat, and the name, in parentheses, can contain spaces
	local pid="$PPID" stat
	while [ "$pid" -gt 1 ] 2>/dev/null; do
		echo "$pid"
		stat="$(cat "/proc/$pid/stat" 2>/dev/null)" || return 0
		stat="${stat##*) }"
		stat="${stat#* }"
		pid="${stat%% *}"
	done
}
function invoking_user {
	#Prints the name of the user who ran wininstall through sudo, and returns 1 if wininstall wasn't run through sudo or root ran it
	if [ -z "$SUDO_USER" ] || [ "$SUDO_USER" = root ] || ! id -u "$SUDO_USER" &>/dev/null; then
		return 1
	fi
	echo "$SUDO_USER"
}
function set_user_command {
	#Sets the array usercommand to a command that runs a program as the user who ran wininstall through sudo, with that user's HOME and USER
	#Programs that talk to the user's desktop or sound server have to run as that user, as those only let their own user in
	#It ends with env, so variables can follow it, and it's just env when wininstall wasn't run through sudo
	#setpriv becomes the program instead of staying behind as its parent like sudo does, so it's used when it's there
	local user
	usercommand=(env)
	user="$(invoking_user)" || return 0
	if type setpriv &>/dev/null; then
		usercommand=(setpriv --reuid="$(id -u "$user")" --regid="$(id -g "$user")" --init-groups env)
	else
		usercommand=(sudo -n -u "$user" -- env)
	fi
	usercommand+=(HOME="$(getent passwd "$user" | cut -d: -f6)" USER="$user" LOGNAME="$user")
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
	if [ "$xpmusicpid" ]; then
		#The player is killed outright, as ffmpeg can take a while to stop when asked to
		kill -KILL -- "-$xpmusicpid" &>/dev/null
	fi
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
function generate_logmount_script {
	cat <<EOF
select disk 1
select partition 1
assign letter=L
EOF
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
function generate_install_scripts {
	#Make scripts directory
	mkdir -p "$tempdir/scripts"
	generate_logmount_script >"$tempdir/scripts/logmount"
	#Now for the log script itself
	generate_log_script >"$tempdir/scripts/logoutput.bat"
	#Next we generate the actual install scripts
	generate_diskpart_script_$fw >"$tempdir/scripts/mountparts"
	#The install script itself, and anything else it needs, comes from the install path
	path_generate_install_script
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
function run_winpe {
	#Boots the generated Windows PE in QEMU with the target disk and the log image attached
	#The Windows PE runs install.bat and powers off when it's done
	local accel=()
	if [ -e "/dev/kvm" ]; then
		accel=(-cpu host)
	else
		echo "Warning: Virtualization is not enabled, running QEMU will be very slow" 1>&2
	fi
	qemu-system-x86_64 -machine pc,accel=kvm:tcg "${accel[@]}" -m 1024 -boot order=d,once=d,menu=off,strict=on -drive file="$tempdir/winpe.iso",if=ide,media=cdrom,readonly=on -drive file="$disk",if=ide,format=raw -drive file="$logloop",if=ide,format=raw -nographic
}
