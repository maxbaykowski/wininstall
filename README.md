# wininstall
Microsoft's setup process, written by a Linux user who got tired of doing things the normal way.

# What is Wininstall?
Wininstall is a bash script that allows you to install Windows entirely within Linux. With this script, you can:
- Install Windows versions starting with Windows XP, on both BIOS and UEFI based systems (UEFI is only supported on Windows 8 or later).
- Bypass all checks for system requirements on Windows 11
- Install Windows to portable media, such as external USB SSD and HDD drives (Windows 8 and later).
- Have a fully functional Windows install up and running in just minutes.
- Set Windows up automatically, answering its first start questions ahead of time, and skip Windows 11's Microsoft account and internet requirements.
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
| Windows Server 2003, Windows 2000 and earlier | Not supported |

Please note that although Windows 7 X64 does have partial support for UEFI firmware, this script currently only supports BIOS mode installs at this time for Windows 7, as noted in the table above. If you attempt to install Windows 7 on UEFI firmware, the script will revert to installing in BIOS mode by default. You might still be able to boot the install, provided that your firmware has UEFI CSM support and that it is enabled in firmware.

## Limitations for machines without hardware virtualization

There are some steps that wininstall cannot perform natively, including laying down boot files and offline driver injection. For these steps, wininstall makes a Windows PE image from the ISO you supplied and boots it using QEMU. For this reason, it is highly recommended that you have hardware virtualization enabled in your PC's firmware. Wininstall still works without it enabled, but the steps that require Windows PE will be slower to complete, especially offline driver injection. A driver pack that would normally take a few minutes to install with virtualization enabled could take an hour or more to complete with it disabled.

## Windows Vista limitations
Windows Vista predates much of the moddern tooling Microsoft introduced for performing manuall Windows installs and image manipulation, including DISM and bcdboot, which only exist in Windows 7 and later. As a result, there are some limitations as to what this script can do during install:
- **Drivers:** Vista does not have DISM, which is used to inject drivers offline. Windows searches for and installs the drivers at first boot instead, wich means critical drivers, such as storage drivers, can't be installed ahead of time, so installing to hardware that requires additional storage drivers is unsupported at this time.
- **Drive letter:** Microsoft built the Vista installation images on drive D:, and never bothered changing it in the setup image. As a result, Windows Vista has a bunch of symbolic links and registry values that all point to D: instead of C:, which leads to setup instantly failing if left unchanged. Wininstall has to change everything to C: manually, and because of this, Python3's `hivex` module is a dependency for Vista installs.
- **Boot configuration:** Vista has no bcdboot, so wininstall has to replicate the BCD entries Vista's own setup would create them. This works most times, but there may be some edge cases where setup throws errors on certain hardware configurations.
- **Boot code:** Windows Vista's `bootsect` tool can't write boot code for NT6, so we skip using `bootsect` entirely for this reason. Also for this reason, `syslinux` is required for a Windows Vista installation. Syslinux's boot code simply starts the active partition, so Windows boots normally.

## Windows XP
Windows XP has no installation image, so wininstall can't apply it the way it does for newer versions. Instead, Windows XP's own Setup installs it, in two parts:
1. **Text mode Setup** runs in QEMU, which shows Setup's text screens right in your terminal. It needs no input, and copies Windows to the partition wininstall made. QEMU closes when it's done.
2. **GUI mode Setup** runs on the computer itself the next time you start it from the disk. It's graphical, and asks for your region, name, product key, computer name and time zone. Screen readers don't work during this part, unless you choose to set Windows up automatically, in which case it needs no input at all.

Things to know before installing Windows XP:
- **Storage drivers:** Windows XP has drivers for IDE controllers, including SATA controllers set to IDE or compatibility mode in the firmware settings, but no drivers for SATA controllers in AHCI mode, RAID controllers or NVMe drives. For any controller other than IDE, wininstall asks for a folder containing a Windows XP storage driver for it, and checks the driver is for that exact controller and the right edition of Windows XP before using it. If your additional drivers already contain one, it's used without asking. Switching the controller to IDE mode avoids needing a driver at all. NVMe drives and removable media are not supported.
- **Processors:** Windows XP chooses between its single and multiple processor versions while text mode Setup runs, and keeps that choice. Wininstall gives QEMU one or two processors to match the computer it's running on, so run wininstall on the computer Windows XP is being installed on.
- **Installation files:** GUI mode Setup installs much of Windows from the installation files, and Windows asks for them again when adding components later. Wininstall copies them to the disk (the I386 folder, plus AMD64 on 64-bit Windows XP, about 540 MB) and leaves them there, so you never need the CD.
- **Additional drivers:** Windows XP only looks for drivers in the exact folders it's given, not in the folders below them. Wininstall copies every folder that contains a driver to `C:\drivers\1`, `C:\drivers\2` and so on, and adds each one to the folders Windows searches.
- **Disk size:** Windows XP without a service pack can only use the first 128 GiB of a disk, so on discs without a service pack the Windows partition ends there. Windows XP with Service Pack 1 or later, and the 64-bit edition, can use the whole disk.
- **Detection:** Windows XP discs are recognized by their tag files and the product name in the installation files. Windows Server 2003 discs use the same tag files, but are turned down, as are Windows 2000 and older versions.

## Setting Windows up automatically
Wininstall can answer the questions Windows asks when it first starts, so Windows goes straight to the desktop. If you choose to, wininstall asks for:
- **Region format, keyboard layout, time zone and computer name:** each one defaults to what the Linux system you're running wininstall from uses, so you can usually just press y. If you'd like something else, a menu of the common choices is shown, and anything not in the menu can be typed in.
- **Display language:** only asked when the Windows image contains more than one language.
- **Product key:** optional. If you don't enter one, Windows Vista, 7, 8 and 8.1 are given the default key for their edition, which installs Windows without activating it, so Windows doesn't stop to ask for one. You can activate Windows with your own key later. Windows 10 and 11 don't ask for a key when they start, and activate by themselves if your computer has a digital license. Windows Vista Starter has no default key, so Windows asks for one when it starts. Windows XP has no default keys, so it requires one.
- **Your account:** a user name, full name and password, and whether to sign in automatically the first time Windows starts. The account is an administrator, the way it would be if Windows asked you.
- **Windows 11:** whether to skip Windows 11's requirement to sign in with a Microsoft account and be connected to the internet. If you say no, Windows asks for your Microsoft account itself when it starts.
- **Windows 10 and 11:** whether to disable telemetry. This turns off the privacy settings Windows turns on by default, sets diagnostic data to the lowest level the edition allows (Home and Pro can't turn it off completely), turns off the service that sends it, and turns off the advertising ID.

For Windows Vista and later, the answers are written to `Windows\Panther\unattend.xml`, which Windows reads when it first starts. The file holds your password, which answer files only lightly encode, so Windows deletes the file the first time you sign in. Windows Vista and 7 are given Windows' recommended update settings.

Windows XP is set up the same way, with a few differences:
- **Answer file:** the answers go in the `WINNT.SIF` answer file text mode Setup already reads, and GUI mode Setup then runs without stopping. Windows XP's own first start screens, Windows Welcome, are skipped.
- **Region formats and time zones:** Windows XP writes these as numbers, so wininstall has its own tables for them, made from the files on Windows XP's disc. Any of the 171 region formats Windows XP has can be typed in by name, such as `hi-IN`, or by locale ID, such as `00000439`, and the fonts each one needs are installed with it. Windows XP is missing many newer time zones, so newer ones are matched to the Windows XP time zone covering the same places. Time zones Windows XP has nothing for can't be used.
- **Your account:** Windows XP's answer file can only set the password of the built in Administrator account, so your account is created by a short script Setup runs when it finishes. The script deletes itself when done, and writes what it did, without your password, to `C:\WINDOWS\wininstall.log`. The Administrator account is given the same password as your account.
- **Text:** Windows XP's answer file is plain text, so your user name, full name and password can only use plain English letters, numbers and symbols, and can't contain double quotes.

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

# AI disclosure notice

Portions of this project were built with the help of Claude Code. If you have a problem with this, simply don't use the project.
