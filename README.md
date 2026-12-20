# wininstall
Microsoft's setup process, written by a Linux user who got tired of doing things the normal way.

# What is Wininstall?
Wininstall is a bash script that allows you to install Windows entirely within Linux. With this script, you can:
- Install Windows versions starting with Windows XP, on both BIOS and UEFI based systems (UEFI is only supported on Windows 8 or later).
- Bypass all checks for system requirements on Windows 11
- Install Windows to portable media, such as external USB SSD and HDD drives (Windows 8 and later).
- Have a fully functional Windows install up and running in just minutes.
- Set up Windows automatically, answering its first start questions before install instead of during Windows Setup. This also allows users to skip Windows 11's forced Microsoft account and internet requirements.

# How to use

Simply run `./wininstall.sh` and follow the onscreen prompts.

# Supported Windows versions

| Version | Supported |
| ----- | ----- |
| Windows 11 | Fully supported |
| Windows 10 | Fully supported |
| Windows 8.1 | Fully supported |
| Windows 8 | Fully supported |
| Windows 7 | Supported on BIOS firmware only |
| Windows Vista | Supported on BIOS firmware only, with limited driver support |
| Windows XP | Supported on BIOS firmware only, 32 and 64 bit, with Windows XP's own Setup finishing the install |
| Windows Server versions, Windows 2000 and earlier | Not supported |

Please note that although Windows Vista and Windows 7 X64 do have partial support for UEFI firmware, this script currently only supports BIOS mode installs at this time, as noted in the table above. If you attempt to install Windows 7 on UEFI firmware, the script will revert to installing in BIOS mode by default. You might still be able to boot the install, provided that your firmware has UEFI CSM support and that it is enabled in firmware.

## Limitations for machines without hardware virtualization

There are some steps that wininstall cannot perform natively, including laying down boot files and offline driver injection. For these steps, wininstall makes a Windows PE image from the ISO you supplied and boots it using QEMU. For this reason, it is highly recommended that you have hardware virtualization enabled in your PC's firmware. Wininstall still works without it enabled, but the steps that require Windows PE will be slower to complete, especially offline driver injection. A driver pack that would normally take a few minutes to install with virtualization enabled could take an hour or more to complete with it disabled.

## Windows Vista limitations
Windows Vista predates much of the moddern tooling Microsoft introduced for performing manuall Windows installs and image manipulation, including DISM and bcdboot, which only exist in Windows 7 and later. As a result, there are some limitations as to what this script can do during install:
- **Drivers:** Vista does not have DISM, which is used to inject drivers offline. Windows searches for and installs the drivers at first boot instead, wich means critical drivers, such as storage drivers, can't be installed ahead of time, so installing to hardware that requires additional storage drivers is unsupported at this time.
- **Drive letter:** Microsoft built the Vista installation images on drive D:, and never bothered changing it in the setup image. As a result, Windows Vista has a bunch of symbolic links and registry values that all point to D: instead of C:, which leads to setup instantly failing if left unchanged. Wininstall has to change everything to C: manually, and because of this, Python3's `hivex` module is a dependency for Vista installs.
- **Boot configuration:** Vista has no bcdboot, so wininstall has to replicate the BCD entries Vista's own setup would create them. This works most times, but there may be some edge cases where setup throws errors on certain hardware configurations.
- **Boot code:** Windows Vista's `bootsect` tool can't write boot code for NT6, so we skip using `bootsect` entirely for this reason. Also for this reason, `syslinux` is required for a Windows Vista installation. Syslinux's boot code simply starts the active partition, so Windows boots normally.

## Windows XP
With Windows XP, there's no Install.WIM file. Windows XP's setup is done in two stages. The first stage is to boot the XP CD and copy the installation files to the internal disk, then reboot from the internal disk and continue the installation.

### Things to know before installing Windows XP:

- **Storage drivers:** Windows XP only has built-in drivers for IDE controllers. SATA controlers became standard in the mid to late 2,000s on most PC's. If you try installing a Windows XP ISO on a disk with any controller other than IDE you'll be asked to provide a storage driver for that disk. NVME controllers are not supported at all.
- **Disk size:** There is a nasty flaw with Windows XP RTM Edition where it can't handle disks larger than 128 Gi (137 GB). When it tries to write past this mark, it wraps around to the beginning of the disk, destroying the file system. If you feed an RTM ISO to wininstall and try to install it to a disk of over 128 GiB the partition will be truncated to what XP RTM allows. If you have a disk larger than 128 GiB and want to use its full capasity, you should try to find an ISO of at least Windows XP SP1, where this issue was fixed.

## Setting Windows up automatically

Wininstall can can create an unattend file, so Windows goes straight to the desktop once it's intsalled. If you choose this option during installation, wininstall asks for:
- **Region format, keyboard layout, time zone and computer name:** each one defaults to the same options selected in your Linux system. If you'd like something else, a menu of the common choices is shown, and anything not in the menu can be typed in.
- **Display language:** only asked when the Windows image contains more than one language.
- **Product key:** optional on Windows Vista and later; required on Windows XP.
- **User account information:** a user name, full name and password, and whether to sign in automatically the first time Windows starts. The account is an administrator, the same as if you set it up in Windows itself.
- **Windows 11:** whether to skip Windows 11's requirement to sign in with a Microsoft account and be connected to the internet. If you say no, Windows asks for your Microsoft account itself when it starts. Please do not bow down to the evil empire, skip the Microsoft account.
- **Windows 10 and 11:** whether to disable telemetry. This turns off the privacy settings Windows turns on by default, sets diagnostic data to the lowest level the edition allows (Home and Pro can't turn it off completely), turns off the service that sends it, and turns off the advertising ID. Turn all this off, Redmond doesn't need your data.

For Windows Vista and later, the answers are written to `Windows\Panther\unattend.xml`,Ton Windows XP the answers are written to the `WINNT.SIF` answer file text mode Setup already reads.On Windows XP the answer file can only set the password of the built in Administrator account, so your account is created by a short script Setup runs when it finishes. The script deletes itself when done, and writes what it did, without your password, to `C:\WINDOWS\wininstall.log`. The Administrator account is given the same password as your account.

## Install.esd files (not supported)
At this time, ISO files that contain an install.esd file, such as the ISO files generated by the Windows Media Creation Tool, are currently **not supported**. If you feed wininstall an ISO with one of these files it will be refused. You should try to use a genuine ISO file directly from Microsoft if possible. I recommend using Mass Grave's [Microsoft Software Download Listing](https://msdl.gravesoft.dev/). It allows you to download genuine Windows ISO's directly from Microsoft's servers. You can also just go to [Microsoft's official site](https://www.microsoft.com/en-us/software-download/windows11) and download the ISO from there.

# Requirements
- A Windows XP or later ISO file, either 32 or 64 bit
- A drive large enough to run Windows

You also need the following programs installed on your system:
- awk
- base64 and iconv, which come with most Linux systems (only needed to set Windows up automatically)
- dosfstools
- mkisofs
- ntfs-3g
- qemu-x86_64, with the curses display for Windows XP
- cabextract (only needed for Windows XP)
- python3 with the hivex module, such as the python3-hivex package (only needed for Windows XP and Vista)
- sfdisk
- syslinux (only needed for Windows Vista)
- wimlib
- zenity (optional; on a desktop, it lets you choose the ISO in a file selection dialog instead of typing its path)

# AI disclosure notice

Portions of this project were built with the help of Claude Code. If you have a problem with this, simply don't use the project.
