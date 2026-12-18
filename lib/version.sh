#Detecting which version of Windows is on the ISO, and which install path handles it
#This file is sourced by wininstall.sh and isn't meant to be run on its own
#The supported Windows versions
supported_versions=("XP" "Vista" "7" "8" "8.1" "10" "11")
#And the minimum disk size for each of them, in bytes
size=("4000000000" "20000000000" "20000000000" "20000000000" "20000000000" "32000000000" "64000000000")
function autodetect_windows_version {
	#We use a little trick to get the major Windows version in the ISO
	local majorversion="$(xmlstarlet sel -t -m '/WIM/IMAGE' -v 'NAME' -n "$tempdir/wiminfo.xml" | awk '{print $2}' | uniq)"
	if [ "$majorversion" ] && [ "$(echo "$majorversion" | wc -l)" = 1 ]; then
		echo "$majorversion"
	else
		return 1
	fi
}
function xp_platform {
	#Prints the platform folder of a Windows XP era disc, I386 for 32-bit or AMD64 for 64-bit
	#Discs of Windows NT 5.1 and 5.2 have a tag file in their root named WIN51 followed by two letters
	#The first letter is the platform, I for 32-bit, A for 64-bit and M for Itanium, and the second is the edition
	local tag
	tag="$(find "$tempdir/iso" -mindepth 1 -maxdepth 1 -type f -iname 'WIN51??' -printf '%f\n' | head -n 1)"
	case "${tag:5:1}" in
	[iI])
		echo "I386"
		;;
	[aA])
		echo "AMD64"
		;;
	*)
		return 1
		;;
	esac
}
function detect_xp {
	#Prints XP if the ISO is a Windows XP disc, and nothing for Windows Server 2003 and older versions of Windows
	#Windows 2000 and older have no WIN51 tag file, and Itanium discs have no platform folder Windows XP can use
	local platform prodspec
	find_file "$tempdir/iso" WIN51 >/dev/null || return 1
	platform="$(xp_platform)" || return 1
	#Windows Server 2003 discs use the same tag files, so the product name in PRODSPEC.INI tells them apart
	prodspec="$(find_file "$tempdir/iso" "$platform/PRODSPEC.INI")" || return 1
	if tr -d '\r' <"$prodspec" | grep -qiE '^[[:space:]]*Product[[:space:]]*=[[:space:]]*"?Windows XP'; then
		echo "XP"
	else
		return 1
	fi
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
function supported_windows_version {
	#Check if the Windows version being installed is Windows XP or higher
	#The major version must be passed as an argument
	#Because bash doesn't support decimal values we have to explisitely check for XP, Vista and Windows 8.1 to
	#avoid errors in the following conditional statement
	if [ "$1" = "XP" ] || [ "$1" = "Vista" ] || [ "$1" = "8.1" ] || { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 7 ]; }; then
		#Version is supported
		true
	else
		#Version can't be recognized
		#This should never execute when using a genuine windows ISO
		echo "Warning: Unrecognized Windows version" 1>&2
		false
	fi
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
function get_build {
	#Prints the build number of an image in the WIM, such as 15063
	#$1 is the image's position in the WIM, the same number image_select returns
	xmlstarlet sel -t -v "/WIM/IMAGE[$1]/WINDOWS/VERSION/BUILD" "$tempdir/wiminfo.xml"
}
function install_path {
	#Prints the name of the install path in lib/paths that installs the given Windows version
	#Windows Vista has none of the newer deployment tools, so it has its own path
	#Windows XP has no WIM image at all, so its own Setup installs it
	case "$1" in
	XP)
		echo "xp"
		;;
	Vista)
		echo "vista"
		;;
	*)
		echo "win7"
		;;
	esac
}
