#Setting Windows up automatically with an answer file
#The answer file answers the questions Windows asks when it first starts, such as the time zone and the user account
#For Windows Vista and later, it is written to Windows\Panther\unattend.xml after the image is applied, which is where Windows looks for one when it first starts
#Windows XP's answer file is a different format, written by lib/paths/xp.sh from the answers asked for here
#Windows XP also writes locales and time zones as numbers instead of names, so it has its own tables in lib/data
#This file is sourced by wininstall.sh and isn't meant to be run on its own
datadir="$libdir/data"
function table_lookup {
	#Prints column $3 of the first line in the table $1 whose column $2 is $4, ignoring case
	#The tables in lib/data are separated by tabs, and lines starting with # are comments
	awk -F'\t' -v column="$2" -v want="$3" -v value="$4" '!/^#/ && tolower($column) == tolower(value) {print $want; exit}' "$1"
}
function table_menu {
	#Shows the second column of a table as a menu, with one more option to type in a value instead
	#$1 is the table, $2 is the menu's title, and $3 is the name of the extra option
	#Sets option to the number chosen, which is the table's line number, or 0 if the extra option was chosen
	grep -v '^#' "$1" | cut -f2 >"$tempdir/tablemenu"
	echo "$3" >>"$tempdir/tablemenu"
	create_menu "$tempdir/tablemenu" "$2"
	if [ "$option" -gt "$(grep -vc '^#' "$1")" ]; then
		option=0
	fi
}
function is_xp {
	[ "$majorversion" = "XP" ]
}
function table_line {
	#Prints column $3 of line $2 in the table $1, not counting comments
	grep -v '^#' "$1" | sed -n "${2}p" | cut -f"$3"
}
function linux_setting {
	#Prints the value of the setting $1 from the first of the files $2... that has it
	#These files are written as NAME=value, sometimes with quotes around the value
	local name="$1" file value
	shift
	for file in "$@"; do
		if [ -f "$file" ]; then
			value="$(sed -n "s/^[[:space:]]*$name=[\"']\{0,1\}\([^\"']*\)[\"']\{0,1\}[[:space:]]*$/\1/p" "$file" | head -n 1)"
			if [ "$value" ]; then
				echo "$value"
				return 0
			fi
		fi
	done
	return 1
}
function linux_timezone {
	#Prints this computer's time zone, such as America/New_York
	local timezone=""
	if type timedatectl &>/dev/null; then
		timezone="$(timedatectl show -p Timezone --value 2>/dev/null)"
	fi
	if [ -z "$timezone" ] && [ -f /etc/timezone ]; then
		timezone="$(head -n 1 /etc/timezone)"
	fi
	if [ -z "$timezone" ]; then
		timezone="$(readlink /etc/localtime | sed -n 's|^.*zoneinfo/||p')"
	fi
	echo "$timezone"
}
function windows_timezone {
	#Prints the Windows name of a time zone given by its Linux or Windows name, or returns 1 if there is none
	local timezone
	timezone="$(table_lookup "$datadir/timezones" 1 2 "$1")"
	if [ -z "$timezone" ]; then
		timezone="$(table_lookup "$datadir/timezones" 2 2 "$1")"
	fi
	#Windows XP has a few time zones newer versions renamed or split up, such as Mexico Standard Time
	if [ -z "$timezone" ] && is_xp; then
		timezone="$(table_lookup "$datadir/timezones-xp" 1 1 "$1")"
	fi
	if [ -z "$timezone" ]; then
		return 1
	fi
	echo "$timezone"
}
function xp_timezone {
	#Prints the Windows XP time zone for a Windows time zone name, or returns 1 if Windows XP has nothing that covers it
	#Newer time zones Windows XP doesn't have are listed with the Windows XP time zone that covers the same places
	awk -F'\t' -v want="$1" '
		!/^#/ {
			if (tolower($1) == tolower(want)) { print $1; found = 1; exit }
			n = split($3, names, ";")
			for (i = 1; i <= n; i++) if (tolower(names[i]) == tolower(want)) { print $1; found = 1; exit }
		}
		END { if (!found) exit 1 }' "$datadir/timezones-xp"
}
function xp_timezone_index {
	#Prints Windows XP's index number for one of its time zones, which is what its answer file uses
	table_lookup "$datadir/timezones-xp" 1 2 "$1"
}
function xp_locale_id {
	#Prints Windows XP's locale ID for a locale given by its name or ID, such as en-US, 409 or 00000409, or returns 1 if Windows XP doesn't have it
	local id
	id="$(table_lookup "$datadir/locales-xp" 2 1 "$1")"
	if [ -z "$id" ] && [[ "$1" =~ ^[0-9A-Fa-f]{1,8}$ ]]; then
		id="$(table_lookup "$datadir/locales-xp" 1 1 "$(printf '%08x' "$((16#$1))")")"
	fi
	if [ -z "$id" ]; then
		return 1
	fi
	echo "$id"
}
function valid_xp_locale {
	xp_locale_id "$1" >/dev/null
}
function xp_language_groups {
	#Prints the language groups Windows XP needs for the region format and keyboard layout, separated by commas
	#Language groups are the fonts and code pages for a family of languages, such as 7 for Japanese, and 1 is always installed
	local keyboardlocale
	keyboardlocale="$(printf '%08x' "$((16#${inputlocale%%:*}))")"
	{
		echo 1
		table_lookup "$datadir/locales-xp" 1 4 "$xplocale"
		table_lookup "$datadir/locales-xp" 1 4 "$keyboardlocale"
	} | sed '/^$/d' | sort -nu | paste -sd,
}
function xp_menu_locales {
	#Prints the lines of the region format menu's table whose locales Windows XP has
	local tag rest
	while IFS=$'\t' read -r tag rest; do
		if [[ "$tag" != "#"* ]] && valid_xp_locale "$tag"; then
			printf '%s\t%s\n' "$tag" "$rest"
		fi
	done <"$datadir/locales"
}
function linux_locale {
	#Prints this computer's region format as a Windows locale name, such as en-US
	#Linux writes locales as en_US.UTF-8, and the format of dates and times comes from LC_TIME, or LANG if that isn't set
	local locale
	locale="$(linux_setting LC_TIME /etc/locale.conf /etc/default/locale || linux_setting LANG /etc/locale.conf /etc/default/locale)"
	if [ -z "$locale" ]; then
		locale="${LC_ALL:-${LC_TIME:-$LANG}}"
	fi
	locale="${locale%%.*}"
	locale="${locale%%@*}"
	if [[ "$locale" =~ ^[a-z]{2,3}_[A-Z]{2}$ ]]; then
		echo "${locale/_/-}"
	fi
}
function linux_keyboard {
	#Prints this computer's keyboard layout, as layout or layout:variant, such as us or us:intl
	#The layout used by graphical desktops is preferred, then the console's keymap
	local layout="" variant="" status=""
	if type localectl &>/dev/null; then
		status="$(localectl status 2>/dev/null)"
		layout="$(sed -n 's/^[[:space:]]*X11 Layout: //p' <<<"$status")"
		variant="$(sed -n 's/^[[:space:]]*X11 Variant: //p' <<<"$status")"
	fi
	if [ -z "$layout" ] || [ "$layout" = "(unset)" ]; then
		layout="$(linux_setting XKBLAYOUT /etc/default/keyboard /etc/X11/xorg.conf.d/00-keyboard.conf)"
		variant="$(linux_setting XKBVARIANT /etc/default/keyboard)"
	fi
	if [ -z "$layout" ] || [ "$layout" = "(unset)" ]; then
		#Console keymaps are named like de-latin1-nodeadkeys, and the layout is the part before the first dash
		layout="$(sed -n 's/^[[:space:]]*VC Keymap: //p' <<<"$status")"
		if [ -z "$layout" ] || [ "$layout" = "(unset)" ]; then
			layout="$(linux_setting KEYMAP /etc/vconsole.conf)"
		fi
		layout="${layout%%-*}"
		variant=""
	fi
	#Several layouts can be set, separated by commas, and the first one is the main one
	layout="${layout%%,*}"
	variant="${variant%%,*}"
	if [ -z "$layout" ] || [ "$layout" = "(unset)" ]; then
		return 1
	fi
	if [ "$variant" ]; then
		echo "$layout:$variant"
	else
		echo "$layout"
	fi
}
function windows_keyboard {
	#Prints the Windows InputLocale value for a Linux keyboard layout, trying the layout with its variant first
	awk -F'\t' -v want="$1" -v layout="${1%%:*}" '
		!/^#/ {
			n = split($3, names, " ")
			for (i = 1; i <= n; i++) {
				if (names[i] == want && !exact) exact = $1
				if (names[i] == layout && !plain) plain = $1
			}
		}
		END {
			if (exact) print exact
			else if (plain) print plain
			else exit 1
		}' "$datadir/keyboards"
}
function valid_computer_name {
	#Windows computer names are at most 15 letters, numbers and hyphens, can't start or end with a hyphen, and can't be only numbers
	[[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,13}[A-Za-z0-9])?$ ]] && [[ ! "$1" =~ ^[0-9]+$ ]]
}
function linux_computer_name {
	#Prints this computer's host name, if Windows can use it as a computer name
	#Names that live systems give every computer, such as localhost, aren't used
	local name
	name="$(hostname 2>/dev/null || cat /etc/hostname 2>/dev/null)"
	name="${name%%.*}"
	case "${name,,}" in
	"" | localhost | localhost-live | localhost.localdomain)
		return 1
		;;
	esac
	#Long names are shortened to Windows' 15 letter limit
	name="${name:0:15}"
	name="${name%%-}"
	if valid_computer_name "$name"; then
		echo "$name"
	else
		return 1
	fi
}
function locale_name {
	#Prints the English name of a Windows locale, or the locale itself if it isn't in the table
	local name
	name="$(table_lookup "$datadir/locales" 1 2 "$1")"
	if [ -z "$name" ] && is_xp; then
		name="$(table_lookup "$datadir/locales-xp" 1 3 "$(xp_locale_id "$1")")"
	fi
	echo "${name:-$1}"
}
function keyboard_name {
	#Prints the name of a keyboard layout, or its InputLocale value if it isn't in the table
	local name
	name="$(table_lookup "$datadir/keyboards" 1 2 "$1")"
	echo "${name:-$1}"
}
function ask_typed {
	#Asks for a typed value, and prints it once the function in $2 accepts it
	#$1 is the prompt, and $3 is the error shown when the value isn't accepted
	local value
	while true; do
		echo "$1" 1>&2
		read -er value
		clear 1>&2
		sleep 0.2
		if "$2" "$value"; then
			echo "$value"
			return 0
		fi
		echo "Error: $3" 1>&2
	done
}
function valid_locale {
	#Windows locale names are a language and a region, sometimes with a script between them, such as en-US or sr-Latn-RS
	#A few regions are a number instead, such as en-029 for English (Caribbean)
	[[ "$1" =~ ^[a-z]{2,3}(-[A-Z][a-z]{3})?-([A-Z]{2}|[0-9]{3})$ ]]
}
function valid_keyboard {
	#InputLocale values are a 4 digit language ID and an 8 digit keyboard layout ID, both in hexadecimal
	[[ "$1" =~ ^[0-9A-Fa-f]{4}:[0-9A-Fa-f]{8}$ ]]
}
function valid_timezone {
	windows_timezone "$1" >/dev/null
}
function ask_language {
	#Asks for the display language, which has to be one of the languages in the chosen image
	local languages="$tempdir/languages" default count
	xmlstarlet sel -t -m "/WIM/IMAGE[$image]/WINDOWS/LANGUAGES/LANGUAGE" -v . -n "$tempdir/wiminfo.xml" | sed '/^$/d' >"$languages"
	count="$(wc -l <"$languages")"
	default="$(xmlstarlet sel -t -v "/WIM/IMAGE[$image]/WINDOWS/LANGUAGES/DEFAULT" "$tempdir/wiminfo.xml")"
	#The region format chosen next is preferred, if the image has that language
	if [ "$userlocale" ] && grep -qixF "$userlocale" "$languages"; then
		default="$(grep -ixF "$userlocale" "$languages")"
	fi
	if [ "$count" -le 1 ]; then
		uilanguage="${default:-$(head -n 1 "$languages")}"
		return 0
	fi
	if [ "$default" ] && [ "$(yes_no "Use $(locale_name "$default") as Windows' display language?")" = y ]; then
		uilanguage="$default"
		return 0
	fi
	local names="$tempdir/languagenames" line
	: >"$names"
	while read -r line; do
		locale_name "$line" >>"$names"
	done <"$languages"
	create_menu "$names" "Select Windows' display language"
	uilanguage="$(sed -n "${option}p" "$languages")"
}
function ask_locale {
	#Asks for the region format, which sets how Windows shows dates, times, numbers and currency
	#Windows XP's menu leaves out the region formats it doesn't have
	local default table="$datadir/locales"
	default="$(linux_locale)"
	if is_xp; then
		table="$tempdir/localemenu"
		xp_menu_locales >"$table"
		if ! valid_xp_locale "$default"; then
			default=""
		fi
	fi
	if [ "$default" ] && [ "$(yes_no "Use $(locale_name "$default") for Windows' region?")" = y ]; then
		userlocale="$default"
	else
		table_menu "$table" "Select Windows' region format" "Another region format"
		if [ "$option" != 0 ]; then
			userlocale="$(table_line "$table" "$option" 1)"
		elif is_xp; then
			userlocale="$(ask_typed "Please enter the name or locale ID of the region format, such as hi-IN or 00000439 for Hindi (India)" valid_xp_locale "Windows XP doesn't have that region format. Names are a language and a region, such as en-US.")"
		else
			userlocale="$(ask_typed "Please enter the name of the region format, such as hi-IN for Hindi (India)" valid_locale "That isn't a region format name. Names are a language and a region, such as en-US.")"
		fi
	fi
	if is_xp; then
		xplocale="$(xp_locale_id "$userlocale")"
	fi
}
function ask_keyboard {
	#Asks for the keyboard layout, offering the one this computer uses, or else the region format's usual layout
	local default="" linux
	if linux="$(linux_keyboard)"; then
		default="$(windows_keyboard "$linux")"
	fi
	if [ -z "$default" ] && is_xp; then
		default="$(table_lookup "$datadir/locales-xp" 1 5 "$xplocale")"
	elif [ -z "$default" ]; then
		default="$(table_lookup "$datadir/locales" 1 3 "$userlocale")"
	fi
	if [ "$default" ] && [ "$(yes_no "Use the $(keyboard_name "$default") keyboard layout?")" = y ]; then
		inputlocale="$default"
		return 0
	fi
	table_menu "$datadir/keyboards" "Select the keyboard layout" "Another keyboard layout"
	if [ "$option" = 0 ]; then
		inputlocale="$(ask_typed "Please enter the keyboard layout as Windows' language ID and layout ID, such as 0409:00000409 for US" valid_keyboard "That isn't a keyboard layout. Layouts are 4 hexadecimal digits, a colon, then 8 hexadecimal digits.")"
	else
		inputlocale="$(table_line "$datadir/keyboards" "$option" 1)"
	fi
}
function ask_timezone {
	#Windows XP's time zone is the one of its own that covers the same places, as it's missing many newer ones
	local default=""
	default="$(windows_timezone "$(linux_timezone)")"
	if is_xp && [ "$default" ]; then
		default="$(xp_timezone "$default")"
	fi
	if [ "$default" ] && [ "$(yes_no "Use $default for Windows' time zone?")" = y ]; then
		timezone="$default"
	else
		table_menu "$datadir/timezone-menu" "Select Windows' time zone" "Another time zone"
		if [ "$option" != 0 ]; then
			timezone="$(table_line "$datadir/timezone-menu" "$option" 1)"
		elif is_xp; then
			timezone="$(windows_timezone "$(ask_typed "Please enter the time zone's Windows name or Linux name, such as Romance Standard Time or Europe/Paris" valid_xp_timezone "Time zone not found, or Windows XP doesn't have it.")")"
		else
			timezone="$(windows_timezone "$(ask_typed "Please enter the time zone's Windows name or Linux name, such as Romance Standard Time or Europe/Paris" valid_timezone "Time zone not found.")")"
		fi
		if is_xp; then
			timezone="$(xp_timezone "$timezone")"
		fi
	fi
	if is_xp; then
		xptimezone="$(xp_timezone_index "$timezone")"
	fi
}
function valid_xp_timezone {
	local timezone
	timezone="$(windows_timezone "$1")" && xp_timezone "$timezone" >/dev/null
}
function ask_computer_name {
	local default
	if default="$(linux_computer_name)" && [ "$(yes_no "Use $default as the computer name, the same as this computer?")" = y ]; then
		computername="$default"
		return 0
	fi
	computername="$(ask_typed "Please enter a computer name. The computer name can be up to 15 letters, numbers and hyphens." valid_computer_name "Computer names can be up to 15 letters, numbers and hyphens, can't start or end with a hyphen, and can't be only numbers.")"
}
function image_edition {
	#Prints the chosen image's edition, such as Professional
	#Windows Vista's images don't record it, but their flags hold the same name in capitals, such as HOMEPREMIUM
	local edition
	edition="$(xmlstarlet sel -t -v "/WIM/IMAGE[$image]/WINDOWS/EDITIONID" "$tempdir/wiminfo.xml")"
	if [ -z "$edition" ]; then
		edition="$(xmlstarlet sel -t -v "/WIM/IMAGE[$image]/FLAGS" "$tempdir/wiminfo.xml")"
	fi
	echo "$edition"
}
function default_product_key {
	#Prints the default key for the chosen image's edition, which installs it without activating it
	#Windows 7 discs list them in sources/product.ini, named by edition, and the table in lib/data has the rest
	local edition productini key=""
	edition="$(image_edition)"
	if [ -z "$edition" ]; then
		return 1
	fi
	if productini="$(find_file "$tempdir/iso" sources/product.ini)"; then
		key="$(tr -d '\r' <"$productini" | awk -F= -v edition="$edition" 'tolower($1) == tolower(edition) {print $2; exit}')"
	fi
	if [ -z "$key" ]; then
		key="$(awk -F'\t' -v version="$majorversion" -v edition="$edition" '!/^#/ && $1 == version && tolower($2) == tolower(edition) {print $3; exit}' "$datadir/productkeys")"
	fi
	if valid_product_key "$key"; then
		echo "$key"
	else
		return 1
	fi
}
function valid_product_key {
	#Product keys are 5 groups of 5 letters and numbers, separated by hyphens
	[[ "${1^^}" =~ ^([A-Z0-9]{5}-){4}[A-Z0-9]{5}$ ]]
}
function valid_or_empty_product_key {
	[ -z "$1" ] || valid_product_key "$1"
}
function ask_product_key {
	#Asks for a product key, using the edition's default key if none is given, so Windows doesn't ask for one when it starts
	#Windows 10 and 11 don't ask for a key when they start, and activate by themselves if the computer has a digital license, so they need no default key
	local default="" empty
	if is_xp; then
		ask_xp_product_key
		return 0
	fi
	if [ "$majorversion" != 10 ] && [ "$majorversion" != 11 ]; then
		default="$(default_product_key)"
	fi
	if [ "$default" ]; then
		empty="press enter to skip. You can activate Windows later."
	elif [ "$majorversion" = 10 ] || [ "$majorversion" = 11 ]; then
		empty="press enter to skip. Windows activates by itself if this computer has a digital license."
	else
		empty="press enter to skip. Windows will ask for one when it first starts."
	fi
	productkey="$(ask_typed "Please enter your product key, or $empty" valid_or_empty_product_key "That isn't a product key. Product keys are 5 groups of 5 letters and numbers, separated by hyphens.")"
	productkey="${productkey^^}"
	if [ -z "$productkey" ]; then
		productkey="$default"
	fi
}
function ask_xp_product_key {
	#Windows XP has no default keys, and without a key its Setup stops to ask for one on a screen screen readers can't read, so a key is required
	while true; do
		echo "Please enter your Windows XP product key" 1>&2
		read -er productkey
		clear 1>&2
		sleep 0.2
		if [ -z "$productkey" ]; then
			echo "Error: The product key cannot be left blank" 1>&2
		elif ! valid_product_key "$productkey"; then
			echo "Error: That isn't a product key. Product keys are 5 groups of 5 letters and numbers, separated by hyphens." 1>&2
		else
			productkey="${productkey^^}"
			return 0
		fi
	done
}
function valid_xp_text {
	#Windows XP's answer file is a plain text file, which can't hold double quotes or letters outside of plain English ones
	#Empty text is accepted, as passwords can be empty
	#Ranges like a-z follow the language Linux is set to, so the check is done byte by byte instead
	[[ "$1" != *\"* ]] && ! LC_ALL=C grep -q '[^ -~]' <<<"$1"
}
function valid_user_name {
	#Windows user names are up to 20 characters, and can't use the characters below, end with a period, or be only periods and spaces
	#Accounts Windows already has can't be created again, and an account can't share the computer's name
	local name="${1,,}"
	if is_xp && ! valid_xp_text "$1"; then
		return 1
	fi
	if [ -z "$1" ] || [ "${#1}" -gt 20 ] || [[ "$1" =~ [\"/\\\[\]:\;\|=,+*?\<\>@[:cntrl:]] ]] || [[ "$1" == *. ]] || [[ "$1" =~ ^[\ .]+$ ]]; then
		return 1
	fi
	case "$name" in
	administrator | guest | defaultaccount | wdagutilityaccount | defaultuser0 | helpassistant | support_388945a0 | "${computername,,}")
		return 1
		;;
	esac
}
function ask_account {
	#Asks for the administrator account Windows creates
	username="$(ask_typed "Please enter a username" valid_user_name "Usernames can be up to 20 characters, can't contain \" / \\ [ ] : ; | = , + * ? < > or @, and can't be Administrator, Guest or the computer's name.")"
	while true; do
		echo "Please enter your full name. Press enter to use $username" 1>&2
		read -er fullname
		clear 1>&2
		sleep 0.2
		if ! is_xp || valid_xp_text "$fullname"; then
			break
		fi
		echo "Error: Windows XP's full name can only use plain English letters, numbers and symbols, and can't contain double quotes." 1>&2
	done
	if [ -z "$fullname" ]; then
		fullname="$username"
	fi
	local again
	while true; do
		echo "Please enter password for user $username. Press enter for none. The password will not be shown." 1>&2
		read -rs password
		clear 1>&2
		sleep 0.2
		echo "Enter password again" 1>&2
		read -rs again
		clear 1>&2
		sleep 0.2
		if [ "$password" != "$again" ]; then
			echo "Error: Passwords do not match. Try again." 1>&2
		elif is_xp && ! valid_xp_text "$password"; then
			echo "Error: Windows XP's password can only use plain English letters, numbers and symbols, and can't contain double quotes." 1>&2
		else
			break
		fi
	done
	if [ "$(yes_no "Sign in to $username automatically the first time Windows starts?")" = y ]; then
		autologon=1
	else
		autologon=""
	fi
}
function windows_8_or_later {
	#Windows 8 added the settings for hiding the account and network pages, and older versions reject answer files that use them
	case "$majorversion" in
	Vista | 7)
		return 1
		;;
	esac
}
function ask_unattend {
	#Asks every question in the answer file, and sets unattend=1 when done
	#Windows 11 and 10 get extra questions for turning off the defaults Microsoft pushes in them
	#Windows XP's language is fixed by its disc, so only newer versions are asked for one
	if ! is_xp; then
		check_reqs "base64" "iconv"
		unattendarch="$(unattend_arch)" || exit 1
	fi
	ask_locale
	if ! is_xp; then
		ask_language
	fi
	ask_keyboard
	ask_timezone
	ask_computer_name
	ask_product_key
	localaccount=1
	if [ "$majorversion" = 11 ] && [ "$(yes_no "Remove requirement for a Microsoft account and create a local account instead?")" = n ]; then
		#Windows asks for a Microsoft account itself, so no account is created here
		localaccount=""
	fi
	if [ "$localaccount" ]; then
		ask_account
	fi
	telemetry=""
	if [ "$majorversion" = 10 ] || [ "$majorversion" = 11 ]; then
		if [ "$(yes_no "Disable Windows $majorversion telemetry?")" = y ]; then
			telemetry=1
		fi
	fi
	unattend=1
}
function unattend_arch {
	#Prints the processor architecture of the chosen image the way answer files write it
	case "$(xmlstarlet sel -t -v "/WIM/IMAGE[$image]/WINDOWS/ARCH" "$tempdir/wiminfo.xml")" in
	0)
		echo "x86"
		;;
	9)
		echo "amd64"
		;;
	12)
		echo "arm64"
		;;
	*)
		echo "Error: The answer file doesn't support this image's processor architecture" 1>&2
		return 1
		;;
	esac
}
function xml_escape {
	sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g' -e "s/'/\&apos;/g" <<<"$1"
}
function unattend_password {
	#Answer files hide passwords by adding the word Password to the end, and writing it as base64 encoded UTF-16
	#This only keeps the password from being read at a glance, which is why Windows deletes the answer file once it's used
	printf '%s' "${1}Password" | iconv -f UTF-8 -t UTF-16LE | base64 -w 0
}
function unattend_component {
	#Prints the opening tag of one of Windows' setup components
	echo "		<component name=\"$1\" processorArchitecture=\"$unattendarch\" publicKeyToken=\"31bf3856ad364e35\" language=\"neutral\" versionScope=\"nonSxS\" xmlns:wcm=\"http://schemas.microsoft.com/WMIConfig/2002/State\" xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\">"
}
function unattend_specialize_commands {
	#Prints the commands Windows runs before its first start questions, which change settings the answer file has no option for
	#Each line is a description and a command, separated by a tab
	if [ "$telemetry" ]; then
		printf '%s\t%s\n' "Lowest diagnostic data level" 'reg.exe add "HKLM\SOFTWARE\Policies\Microsoft\Windows\DataCollection" /v AllowTelemetry /t REG_DWORD /d 0 /f'
		printf '%s\t%s\n' "Turn off the telemetry service" 'reg.exe add "HKLM\SYSTEM\CurrentControlSet\Services\DiagTrack" /v Start /t REG_DWORD /d 4 /f'
		printf '%s\t%s\n' "Turn off the advertising ID" 'reg.exe add "HKLM\SOFTWARE\Policies\Microsoft\Windows\AdvertisingInfo" /v DisabledByGroupPolicy /t REG_DWORD /d 1 /f'
	fi
	if [ "$majorversion" = 11 ] && [ "$localaccount" ]; then
		#Lets Windows 11 finish setting up without an internet connection
		printf '%s\t%s\n' "Allow setup without the internet" 'reg.exe add "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\OOBE" /v BypassNRO /t REG_DWORD /d 1 /f'
	fi
}
function unattend_logon_commands {
	#Prints the commands run the first time someone signs in, in the same format as unattend_specialize_commands
	#The answer file holds the account's password, so it's deleted once Windows is done with it
	printf '%s\t%s\n' "Delete the answer file" 'cmd.exe /c del /f /q "%WINDIR%\Panther\unattend.xml"'
	if [ "$autologon" ]; then
		#Signing in automatically leaves the password in the registry
		printf '%s\t%s\n' "Remove the automatic sign in password" 'reg.exe delete "HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" /v DefaultPassword /f'
	fi
}
function unattend_commands {
	#Prints a list of commands from $3 as answer file XML
	#$1 is the list's element, $2 is each command's element, and $4 is the element holding the command itself
	#Windows lists each command's settings in alphabetical order, so the command comes first or last depending on its element's name
	local commands order=0 description command
	commands="$("$3")"
	if [ -z "$commands" ]; then
		return 0
	fi
	echo "			<$1>"
	while IFS=$'\t' read -r description command; do
		order=$((order + 1))
		echo "				<$2 wcm:action=\"add\">"
		if [ "$4" = "CommandLine" ]; then
			echo "					<$4>$(xml_escape "$command")</$4>"
		fi
		echo "					<Description>$(xml_escape "$description")</Description>"
		echo "					<Order>$order</Order>"
		if [ "$4" != "CommandLine" ]; then
			echo "					<$4>$(xml_escape "$command")</$4>"
		fi
		echo "				</$2>"
	done <<<"$commands"
	echo "			</$1>"
}
function generate_unattend {
	#Prints the answer file
	local encoded=""
	if [ "$localaccount" ]; then
		encoded="$(unattend_password "$password")"
	fi
	cat <<EOF
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend">
	<settings pass="specialize">
$(unattend_component Microsoft-Windows-Shell-Setup)
			<ComputerName>$computername</ComputerName>
EOF
	if [ "$productkey" ]; then
		echo "			<ProductKey>$productkey</ProductKey>"
	fi
	cat <<EOF
		</component>
EOF
	if [ "$(unattend_specialize_commands)" ]; then
		unattend_component Microsoft-Windows-Deployment
		unattend_commands RunSynchronous RunSynchronousCommand unattend_specialize_commands Path
		echo "		</component>"
	fi
	cat <<EOF
	</settings>
	<settings pass="oobeSystem">
$(unattend_component Microsoft-Windows-International-Core)
			<InputLocale>$inputlocale</InputLocale>
			<SystemLocale>$userlocale</SystemLocale>
			<UILanguage>$uilanguage</UILanguage>
			<UserLocale>$userlocale</UserLocale>
		</component>
$(unattend_component Microsoft-Windows-Shell-Setup)
EOF
	if [ "$autologon" ]; then
		cat <<EOF
			<AutoLogon>
				<Enabled>true</Enabled>
				<LogonCount>1</LogonCount>
				<Password>
					<Value>$encoded</Value>
					<PlainText>false</PlainText>
				</Password>
				<Username>$(xml_escape "$username")</Username>
			</AutoLogon>
EOF
	fi
	unattend_commands FirstLogonCommands SynchronousCommand unattend_logon_commands CommandLine
	echo "			<OOBE>"
	echo "				<HideEULAPage>true</HideEULAPage>"
	if windows_8_or_later; then
		#Settings are in alphabetical order, as Windows lists them
		if [ "$localaccount" ]; then
			echo "				<HideLocalAccountScreen>true</HideLocalAccountScreen>"
		fi
		echo "				<HideOEMRegistrationScreen>true</HideOEMRegistrationScreen>"
		if [ "$localaccount" ]; then
			echo "				<HideOnlineAccountScreens>true</HideOnlineAccountScreens>"
			echo "				<HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>"
		fi
	else
		#Windows Vista and 7 ask whether the network is at home, work or in a public place, and public is the safest
		echo "				<NetworkLocation>Other</NetworkLocation>"
	fi
	#ProtectYourPC 3 turns off the privacy settings in Windows 10 and 11, while 1 uses Windows' recommended settings
	if [ "$telemetry" ]; then
		echo "				<ProtectYourPC>3</ProtectYourPC>"
	else
		echo "				<ProtectYourPC>1</ProtectYourPC>"
	fi
	echo "			</OOBE>"
	echo "			<TimeZone>$timezone</TimeZone>"
	if [ "$localaccount" ]; then
		cat <<EOF
			<UserAccounts>
				<LocalAccounts>
					<LocalAccount wcm:action="add">
						<DisplayName>$(xml_escape "$fullname")</DisplayName>
						<Group>Administrators</Group>
						<Name>$(xml_escape "$username")</Name>
						<Password>
							<Value>$encoded</Value>
							<PlainText>false</PlainText>
						</Password>
					</LocalAccount>
				</LocalAccounts>
			</UserAccounts>
EOF
	fi
	cat <<EOF
		</component>
	</settings>
</unattend>
EOF
}
function write_unattend {
	#Writes the answer file to Windows\Panther on the Windows partition
	is_blk "$datapart"
	mount --mkdir "$datapart" "$tempdir/windows" || return 1
	local windows panther result=0
	if ! windows="$(find_file "$tempdir/windows" Windows)"; then
		echo "Error: The Windows folder wasn't found on $datapart" 1>&2
		umount "$tempdir/windows"
		return 1
	fi
	panther="$(find_file "$windows" Panther)" || panther="$windows/Panther"
	mkdir -p "$panther" || result=1
	if [ "$result" = 0 ]; then
		generate_unattend >"$panther/unattend.xml" || result=1
	fi
	umount "$tempdir/windows" || result=1
	return "$result"
}
