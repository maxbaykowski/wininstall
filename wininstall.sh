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
#The functions live in the lib folder next to this script, which is found even when the script is run through a symlink
#lib/paths holds one install path per family of Windows versions, and only the one for the detected version is loaded
libdir="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/lib"
for i in common iso version disk unattend; do
	if ! source "$libdir/$i.sh"; then
		echo "Error: Could not load $libdir/$i.sh" 1>&2
		exit 1
	fi
done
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
#Call ISO select, which prompts the user to select a Windows ISO.

iso="$(iso_select)"
#Mount the selected ISO and exit if it fails
if ! iso_mount; then
	echo "Error: Could not mount ISO image" 1>&2
	exit 1
fi
#Windows XP and older have no install.wim, so their discs are recognized by the files Setup uses instead
if is_setup_media; then
	#Only Windows XP is supported, Windows Server 2003 and older versions get the same warning as any other unsupported version
	majorversion="$(detect_xp)"
#Now we detect if the ISO was made with Microsoft's Media Creation Tool
elif detect_mct; then
	#Error out, because MCT sucks!
	echo "Error: ISOs containing an install.esd file, such as those created with Microsoft's Media Creation Tool, are not supported" 1>&2
	exit 1
#Also check if ISO contains an install.wim file
elif ! contains_wim; then
	echo "Error: ISO does not contain an install.wim file" 1>&2
	exit 1
fi
if [ "$wimpath" ]; then
	#Now we need to extract the WIM XML and parse it
	extract_xml "$wimpath"
	#Next we run the get_version function to detect the Windows version we're dealing with
	majorversion=$(get_version)
fi
#Check if version is supported
if ! supported_windows_version "$majorversion"; then
	exit 1
fi
#print the Windows version to the terminal
if [ "$majorversion" ]; then
	
	echo "Windows $majorversion detected."
fi
#Load the install path for this version of Windows, which defines the path_ hook functions used below
if ! source "$libdir/paths/$(install_path "$majorversion").sh"; then
	echo "Error: Could not load the install path for Windows $majorversion" 1>&2
	exit 1
fi
#Let the install path check its requirements and adjust settings, such as the firmware type, before anything is chosen
path_prepare
#Get the minimum required space for this Windows version
minsize=$(min_size "$majorversion")
if [ -z "$minsize" ]; then
	echo "Error: Could not determine the minimum disk size for Windows $majorversion" 1>&2
	exit 1
fi
#Select the WIM image to be installed
#Windows XP has no WIM image, as its Setup installs it from the disc
if [ "$wimpath" ]; then
	image=$(image_select)
fi
#Prompt the user whether to install drivers
case "$(yes_no "Install additional drivers?")" in
y)
	drivers="$(ask_driver_dir)"
	;;
n)
	echo "Not installing additional drivers." 1>&2
	;;
esac
#Ask whether to answer Windows' first start questions now, with an answer file
#Windows Vista and later get unattend.xml, written after the image is applied, and Windows XP's answers go in the WINNT.SIF its install path writes
case "$(yes_no "Set Windows $majorversion up automatically? You will be prompted with the setup questions normally presented during OOBE.")" in
y)
	ask_unattend
	;;
n)
	echo "Windows $majorversion will ask its setup questions during OOBE." 1>&2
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
#An empty winre variable means no recovery partition is created and recovery is not registered
path_detect_recovery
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
path_after_partition
#Windows XP has no image to apply, so its install path runs Windows Setup instead of the Windows PE
if [ -z "$wimpath" ]; then
	format_partitions_$fw
	#Formatting turns on exiting at the first error, but path_install handles its own errors
	set +e
	path_install
	logresult=$?
else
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
	path_before_apply
	#The next step is to apply the WIM file itself
	echo "Applying the Windows image"
	wimapply "$wimpath" "$image" "$datapart"
	path_after_apply
	if [ "$drivers" ]; then
		echo "Copying drivers..."
		copy_drivers "$drivers" || echo "Error: some drivers failed to copy" 1>&2
	fi
	if [ "$unattend" ]; then
		echo "Writing the answer file"
		write_unattend
	fi
	set +e
	echo "Running the Windows PE in QEMU to finish install"
	run_winpe
	#Print the log to stdout which contains the WIndows command lin output
	read_log
	logresult=$?
	#Some install paths finish the install from Linux once the Windows PE is done
	if [ "$logresult" != 1 ] && ! path_after_pe; then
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
