#Selecting the target disk, partitioning, formatting, and the diskpart scripts the Windows PE uses to find the partitions
#Recovery partitions are only created when the install path sets winre, and installs paths can ask for a single
#partition by setting singlepartition
#This file is sourced by wininstall.sh and isn't meant to be run on its own
function list_disks {
	#Writes a menu line for every disk to $tempdir/disks, describing it by model, size and how it's connected
	#The device path of each disk goes in the disklist array, in the same order, so a menu choice can be turned back into a device
	#lsblk -I limits the list to the major device numbers of SCSI, SATA, USB, NVMe and SD card disks
	local dev model vendor tran rm line serial i
	disklist=()
	local lines=()
	while read -r dev; do
		disklist+=("$dev")
		#Each value is read separately, because models and vendors can contain spaces
		model="$(lsblk -dno MODEL "$dev" | awk '{$1=$1; print}')"
		vendor="$(lsblk -dno VENDOR "$dev" | awk '{$1=$1; print}')"
		tran="$(lsblk -dno TRAN "$dev" | awk '{$1=$1; print}')"
		rm="$(lsblk -dno RM "$dev" | awk '{$1=$1; print}')"
		#Add the vendor in front of the model, unless the model already starts with it or it's a generic vendor like ATA or USB
		if [ "$vendor" ] && [ "$vendor" != "ATA" ] && [ "$vendor" != "USB" ] && [[ "${model,,}" != "${vendor,,}"* ]]; then
			model="$vendor${model:+ $model}"
		fi
		line="${model:-Unknown disk}, $(print_in_human_readable_format "$(lsblk -bdno SIZE "$dev")")"
		case "$tran" in
		"") ;;
		nvme) line+=", NVMe" ;;
		mmc) line+=", SD card" ;;
		*) line+=", ${tran^^}" ;;
		esac
		if [ "$rm" = "1" ]; then
			line+=", removable"
		fi
		lines+=("$line")
	done < <(lsblk -dI3,8,65,66,67,68,69,70,71,128,129,130,131,132,133,134,135,179,180,259 -rnp -o NAME)
	#Two identical disks would get identical lines, so those get their serial number added to tell them apart
	#Duplicates are found in a copy of the list, so adding a serial to one disk doesn't hide its twin
	local original=("${lines[@]}")
	for i in "${!lines[@]}"; do
		if [ "$(printf '%s\n' "${original[@]}" | grep -cxF -- "${original[$i]}")" -gt 1 ]; then
			serial="$(lsblk -dno SERIAL "${disklist[$i]}" | awk '{$1=$1; print}')"
			lines[$i]+=", serial ${serial:-unknown}"
		fi
	done
	printf '%s\n' "${lines[@]}" >"$tempdir/disks"
	#The last option refreshes the list
	echo "Refresh" >>"$tempdir/disks"
}
function check_legacy_disk {
	#Windows 7 and earlier can't be installed to removable media, and have no NVMe driver
	#Prints an error and returns 1 if the disk in $1 can't be used, using majorversion to name the Windows version
	if is_removable "$1"; then
		echo "Error: Windows $majorversion cannot be installed to removable media" 1>&2
		return 1
	elif [ "$(lsblk -dno TRAN "$1" | awk '{$1=$1; print}')" = "nvme" ]; then
		echo "Error: NVMe drives are not supported by Windows $majorversion" 1>&2
		return 1
	fi
}
function disk_select {
	local i=""
	#Print disks to a file
	list_disks
	while [ -z "$i" ]; do
		#Here comes the fun part
		create_menu "$tempdir/disks" "Please Select the Disk where Windows should be installed"
		if [ "$itemname" = "Refresh" ]; then
			#create_menu uses i as well, so it has to be cleared for the loop to show the menu again
			unset i
			#Print disks to file, overwriting the original
			list_disks
			continue
		fi
		#The menu shows disks by model, so the option number is used to find the device itself
		local i="${disklist[$(($option - 1))]}"
		#The install path can turn down disks its Windows version can't use, after printing why
		if ! path_check_disk "$i"; then
			unset i
			continue
		elif [ "$(lsblk -bdrnoSIZE "$i")" -lt "$minsize" ]; then
			#The disk is too small
			echo "Error: a disk of $(print_in_human_readable_format $minsize) or larger is required for Windows $majorversion" 1>&2
			unset i
			continue
		fi
	done
	#All checks have completed, so we save the disk
	disk="$i"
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
function part_table {
	is_blk "$1"
	#Prints the disk partition table type
	lsblk -dnroPTTYPE "$1"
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
function generate_sfdisk_script_bios {
	is_blk "$1"
	local total="$(total_sectors "$1")"
	#We get the last usable sector by subtracting 1
	local last="$(($total - 1))"
	#Now we align that value to the nearest one MiB boundary
	local alignedend="$(align_down "$last" "$1")"
	#Some Windows versions can't reach the whole disk, so their install path sets partitionlimit to the size in bytes they can use
	#The partitions then end at that limit instead, like Windows XP without a service pack, which stops at 128 GiB
	if [ "$partitionlimit" ]; then
		local limit="$(align_down "$(size_to_sectors "$partitionlimit" "$1")" "$1")"
		if [ "$alignedend" -gt "$limit" ]; then
			alignedend="$limit"
		fi
	fi
	local used="$(alignment_value "$1")"
	#Print the script header
	cat <<EOF
label: dos
device: $1
unit: sectors
EOF
	#Removable media use a single partition, and so does any install path that sets singlepartition
	if is_removable $1 || [ "$singlepartition" ]; then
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
	if { is_removable "$1" || [ "$singlepartition" ]; } && [ -z "$datapart" ] && [ -z "$datanum" ]; then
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
function format_winre {
	is_blk "$winrepart"
	mkfs.ntfs -f "$winrepart"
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
