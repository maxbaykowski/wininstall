#Selecting and mounting the Windows ISO, and choosing the image to install from its install.wim
#This file is sourced by wininstall.sh and isn't meant to be run on its own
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
function desktop_variables {
	#Sets the array desktopvars to the variables a program needs to open a window on the desktop wininstall was started from, and returns 1 if there's no desktop
	#sudo clears most of them, so they're read from the first process above wininstall that has them, such as sudo itself, the shell or the terminal window
	#Root can read the variables every process started with in /proc/PID/environ
	local pid variable found display
	desktopvars=()
	for pid in $(parent_processes); do
		found=()
		display=""
		while IFS= read -r -d '' variable; do
			case "$variable" in
			DISPLAY=?* | WAYLAND_DISPLAY=?*)
				found+=("$variable")
				display=1
				;;
			XAUTHORITY=* | XDG_RUNTIME_DIR=* | DBUS_SESSION_BUS_ADDRESS=* | XDG_SESSION_TYPE=* | XDG_CURRENT_DESKTOP=* | LANG=* | LC_*=*)
				found+=("$variable")
				;;
			esac
		done 2>/dev/null <"/proc/$pid/environ"
		if [ "$display" ]; then
			desktopvars=("${found[@]}")
			return 0
		fi
	done
	return 1
}
function iso_dialog {
	#Prints the path of the ISO chosen in zenity's file selection dialog, and returns 1 if zenity or a desktop isn't there, or the dialog was closed without choosing one
	#zenity runs as the user who ran wininstall through sudo, as their desktop only lets them open windows on it
	local usercommand desktopvars
	type zenity &>/dev/null || return 1
	desktop_variables || return 1
	set_user_command
	"${usercommand[@]}" "${desktopvars[@]}" zenity --file-selection --title="Select the Windows ISO to install" --file-filter="ISO images | *.iso *.ISO" --file-filter="All files | *" </dev/null 2>/dev/null
}
function iso_select {
	#On a desktop with zenity, the ISO is chosen in a file selection dialog, and otherwise, or if the dialog is closed, its path is typed in
	local dialog=1
	while [ -z "$iso" ]; do
		if [ "$dialog" ] && iso="$(iso_dialog)" && [ "$iso" ]; then
			:
		else
			unset dialog
			#Prompt the user for the ISO file path
			echo "Please enter the path of the ISO file to install" 1>&2
			read -e iso
			clear 1>&2
			sleep 0.2
		fi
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
function iso_mount {
	mount --mkdir -r "$iso" "$tempdir/iso"
}
function iso_umount {
	umount -q "$tempdir/iso"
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
function is_setup_media {
	#Windows XP and older have no WIM image, their Setup installs Windows from the files in a platform folder instead
	#Text mode Setup reads TXTSETUP.SIF from I386 on 32-bit discs, AMD64 on 64-bit discs, and IA64 on Itanium discs
	local platform
	for platform in I386 AMD64 IA64; do
		if find_file "$tempdir/iso" "$platform/TXTSETUP.SIF" >/dev/null; then
			return 0
		fi
	done
	return 1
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
function extract_xml {
	wiminfo --extract-xml "$tempdir/wiminfo.xml" "$1"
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
