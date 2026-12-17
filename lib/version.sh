#Detecting which version of Windows is on the ISO, and which install path handles it
#This file is sourced by wininstall.sh and isn't meant to be run on its own
#The supported Windows versions
supported_versions=("Vista" "7" "8" "8.1" "10" "11")
#And the minimum disk size for each of them, in bytes
size=("20000000000" "20000000000" "20000000000" "20000000000" "32000000000" "64000000000")
function autodetect_windows_version {
	#We use a little trick to get the major Windows version in the ISO
	local majorversion="$(xmlstarlet sel -t -m '/WIM/IMAGE' -v 'NAME' -n "$tempdir/wiminfo.xml" | awk '{print $2}' | uniq)"
	if [ "$majorversion" ] && [ "$(echo "$majorversion" | wc -l)" = 1 ]; then
		echo "$majorversion"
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
	case "$1" in
	Vista)
		echo "vista"
		;;
	*)
		echo "win7"
		;;
	esac
}
