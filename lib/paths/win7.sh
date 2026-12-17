#The install path for Windows 7 and later
#These versions have bcdboot, bootsect and DISM in their Windows PE, so most of the work is done there
#This file is sourced by wininstall.sh once the Windows version is known, and isn't meant to be run on its own
#
#Every install path defines the same hook functions, which wininstall.sh calls at fixed points:
#path_prepare                   Checks requirements and adjusts settings before anything is chosen or touched
#path_detect_recovery           Sets winre to the recovery image to install, or leaves it empty for no recovery partition
#path_after_partition           Runs after the disk is partitioned, before formatting
#path_generate_install_script   Writes install.bat, and anything else the Windows PE needs, to $tempdir/scripts
#path_before_apply              Runs after formatting, just before the Windows image is applied
#path_after_apply               Runs after the Windows image is applied
#path_after_pe                  Runs after the Windows PE finished without failing, and returns 1 if the install failed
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
function generate_install_script_bios {
	#This is the function that will set up BCD entries as well as register WindowsRE (if present)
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
function path_prepare {
	#Windows 7 only partly supports UEFI, so it's always installed in BIOS mode
	if [ "$majorversion" = "7" ] && [ "$fw" != "bios" ]; then
		echo "Warning: Installing Windows $majorversion on UEFI firmware is unsupported, reverting to BIOS" 1>&2
		fw="bios"
		read -t 1
	fi
}
function path_detect_recovery {
	#On Windows 7 and 8 we leave recovery alone, as OOBE sets it up from the image in System32\Recovery
	#Removable disks never get a recovery partition
	#An empty winre variable means no recovery partition is created and recovery is not registered
	if ! is_removable "$disk" && [ "$majorversion" != "7" ] && [ "$majorversion" != "8" ]; then
		winre="$(detect_winre)"
	fi
}
function path_after_partition {
	:
}
function path_generate_install_script {
	generate_install_script_$fw >"$tempdir/scripts/install.bat"
}
function path_before_apply {
	if [ "$winre" ]; then
		#We copy the recovery environment
		echo "Copying Windows Recovery Environment..."
		copy_winre
	fi
}
function path_after_apply {
	:
}
function path_after_pe {
	:
}
