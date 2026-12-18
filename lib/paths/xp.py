#Helper for the Windows XP install path in xp.sh, which runs it with python3
#It reads driver INF files and edits the registry of the installed Windows XP with hivex
#Usage:
#xp.py find FOLDER PLATFORM ADDRESS SOURCE    Finds a storage driver for the PCI controller at ADDRESS in FOLDER, and prints its INF
#                                             SOURCE is the disc's platform folder, used to check Windows XP has everything the driver uses
#xp.py storage ROOT PLATFORM ADDRESS INF      Installs the storage driver in INF as the driver Windows XP boots from
#xp.py ide ROOT ADDRESS TXTSETUP              Sets up Windows XP's own IDE driver for the controller, and prints the driver's name
#xp.py drivers ROOT FOLDER...                 Copies every driver in the folders to ROOT\drivers and sets the driver search path
#ROOT is the folder the Windows XP partition is mounted on, PLATFORM is I386 or AMD64, and ADDRESS is a PCI address like 0000:00:1f.2
import os, re, shutil, sys
#Storage drivers are in one of these classes, SCSI and RAID controllers or IDE and SATA controllers
STORAGE_CLASSES = {'scsiadapter': '{4D36E97B-E325-11CE-BFC1-08002BE10318}', 'hdc': '{4D36E96A-E325-11CE-BFC1-08002BE10318}'}
#The INF platform name, the newest Windows version, and the PE machine type for each platform
#Windows XP is version 5.1, and the 64-bit edition is built from Windows Server 2003, which is version 5.2
PLATFORMS = {'I386': ('ntx86', (5, 1), 0x14c, '32-bit'), 'AMD64': ('ntamd64', (5, 2), 0x8664, '64-bit')}
class DriverError(Exception):
	pass
def find(root, path):
	#NTFS is case insensitive, but Linux isn't, so each part of the path is matched without case
	current = root
	for part in [p for p in re.split(r'[\\/]', path) if p]:
		try:
			matches = [entry for entry in os.listdir(current) if entry.lower() == part.lower()]
		except OSError:
			return None
		if not matches:
			return None
		current = os.path.join(current, matches[0])
	return current
def split_fields(text):
	#Splits an INF line on commas, leaving commas inside quotes alone, and removes the quotes
	fields, current, quoted, i = [], '', False, 0
	while i < len(text):
		char = text[i]
		if char == '"':
			#Two quotes inside a quoted string are a quote
			if quoted and text[i + 1:i + 2] == '"':
				current += '"'
				i += 1
			else:
				quoted = not quoted
		elif char == ',' and not quoted:
			fields.append(current.strip())
			current = ''
		else:
			current += char
		i += 1
	fields.append(current.strip())
	return fields
def split_key(line):
	#Splits an INF line into the part before the first = and the rest, or returns None as the key if there's no =
	quoted = False
	for i, char in enumerate(line):
		if char == '"':
			quoted = not quoted
		elif char == '=' and not quoted:
			return line[:i].strip(), line[i + 1:]
	return None, line
def strip_comment(line):
	quoted = False
	for i, char in enumerate(line):
		if char == '"':
			quoted = not quoted
		elif char == ';' and not quoted:
			return line[:i]
	return line
class Inf:
	def __init__(self, path):
		self.path = path
		with open(path, 'rb') as f:
			data = f.read()
		#INF files are either Unicode with a byte order mark, or use the Windows code page
		if data[:2] == b'\xff\xfe':
			text = data[2:].decode('utf-16le', 'replace')
		elif data[:3] == b'\xef\xbb\xbf':
			text = data[3:].decode('utf-8', 'replace')
		else:
			text = data.decode('latin-1')
		self.sections = {}
		section, pending = None, ''
		for raw in text.splitlines():
			line = strip_comment(raw).strip()
			#A backslash at the end of a line continues it on the next one
			if line.endswith('\\'):
				pending += line[:-1]
				continue
			line, pending = (pending + line).strip(), ''
			if not line:
				continue
			if line.startswith('[') and ']' in line:
				section = line[1:line.index(']')].strip().lower()
				self.sections.setdefault(section, [])
			elif section is not None:
				self.sections[section].append(line)
		self.strings = {}
		for line in self.sections.get('strings', []):
			key, value = split_key(line)
			if key:
				self.strings[key.strip('"').lower()] = split_fields(value)[0]
	def expand(self, text):
		#Replaces %name% with the string it stands for, numbers like %12% are folder IDs and are left alone
		return re.sub(r'%([^%]*)%', lambda m: '%' if not m.group(1) else self.strings.get(m.group(1).lower(), m.group(0)), text)
	def has(self, section):
		return section.lower() in self.sections
	def entries(self, section):
		#Yields the key and fields of every line in a section, with strings expanded
		for line in self.sections.get(section.lower(), []):
			key, value = split_key(line)
			yield (self.expand(key).strip('"') if key is not None else None), [self.expand(field) for field in split_fields(value)]
	def values(self, section):
		return {key.lower(): fields for key, fields in self.entries(section) if key}
def storage_class(inf):
	#Prints the class GUID if the INF installs a storage controller driver
	version = inf.values('Version')
	name = (version.get('class') or [''])[0].lower()
	guid = (version.get('classguid') or [''])[0].upper()
	if name in STORAGE_CLASSES:
		return STORAGE_CLASSES[name]
	if guid in STORAGE_CLASSES.values():
		return guid
	return None
def decoration_rank(decoration, platform, newer=False):
	#Returns how well an INF platform decoration like NTx86.5.1 fits, or None if Windows XP can't use it
	#With newer set, decorations for newer versions of Windows are allowed, which is used to explain why a driver was turned down
	name, newest = PLATFORMS[platform][:2]
	parts = decoration.lower().split('.')
	if parts[0] not in ('nt', name):
		return None
	version = (0, 0)
	if len(parts) > 1 and parts[1]:
		try:
			version = (int(parts[1]), int(parts[2]) if len(parts) > 2 and parts[2] else 0)
		except ValueError:
			return None
		#Sections for newer versions of Windows, like NTamd64.6.0, are skipped
		if version > newest and not newer:
			return None
	return (parts[0] == name, version)
def model_sections(inf, platform, newer=False):
	#Yields the models sections Windows XP reads, which list the devices each manufacturer's drivers are for
	for key, fields in inf.entries('Manufacturer'):
		if not fields or not fields[0]:
			continue
		ranked = [(decoration_rank(d, platform, newer), d) for d in fields[1:] if d]
		ranked = [entry for entry in ranked if entry[0] is not None]
		if ranked:
			yield fields[0] + '.' + max(ranked)[1]
		elif platform == 'I386':
			#32-bit Windows uses the undecorated section when no decoration fits, 64-bit Windows never does
			yield fields[0]
def install_section(inf, name, platform):
	#Picks the platform specific install section, like name.NTx86, falling back to name.NT and then name
	for section in (name + '.' + PLATFORMS[platform][0], name + '.nt', name):
		if inf.has(section):
			return section
	return None
def match_device(inf, platform, ids, newer=False):
	#Returns the rank, install section and hardware ID of the best match for the controller, or None
	best = None
	for models in model_sections(inf, platform, newer):
		for key, fields in inf.entries(models):
			if len(fields) < 2:
				continue
			for hwid in fields[1:]:
				if hwid.upper() in ids:
					rank = ids.index(hwid.upper())
					if best is None or rank < best[0]:
						best = (rank, fields[0], hwid.upper())
	return best
class PeFile:
	#Reads the parts of a Windows program or driver file that tell which functions it uses from other files
	def __init__(self, path):
		with open(path, 'rb') as f:
			self.data = data = f.read()
		if data[:2] != b'MZ' or len(data) < 64:
			raise ValueError('not a PE file')
		offset = int.from_bytes(data[60:64], 'little')
		if data[offset:offset + 4] != b'PE\0\0':
			raise ValueError('not a PE file')
		self.machine = self.number(offset + 4, 2)
		sections = self.number(offset + 6, 2)
		optional = offset + 24
		#64-bit files have 8 byte addresses, which moves the data directories and the import entries
		self.wide = self.number(optional, 2) == 0x20b
		self.directories = optional + (112 if self.wide else 96)
		self.sections = []
		header = optional + self.number(offset + 20, 2)
		for i in range(sections):
			entry = header + 40 * i
			size = max(self.number(entry + 8), self.number(entry + 16))
			self.sections.append((self.number(entry + 12), size, self.number(entry + 20)))
	def number(self, offset, size=4):
		return int.from_bytes(self.data[offset:offset + size], 'little')
	def offset(self, address):
		#Turns an address in memory into a position in the file
		for start, size, raw in self.sections:
			if start <= address < start + size:
				return address - start + raw
		raise ValueError('bad address')
	def text(self, offset):
		return self.data[offset:self.data.index(b'\0', offset)].decode('latin-1')
	def imports(self):
		#Returns each file this one uses, with the names of the functions it uses from it
		result = {}
		address = self.number(self.directories + 8)
		if not address:
			return result
		entry = self.offset(address)
		width = 8 if self.wide else 4
		while self.number(entry + 12):
			module = self.text(self.offset(self.number(entry + 12)))
			thunk = self.offset(self.number(entry) or self.number(entry + 16))
			names = []
			while self.number(thunk, width):
				value = self.number(thunk, width)
				#Functions used by number rather than name have the top bit set
				if not value >> (width * 8 - 1):
					names.append(self.text(self.offset(value & 0x7fffffff) + 2))
				thunk += width
			result.setdefault(module.lower(), []).extend(names)
			entry += 20
		return result
	def exports(self):
		address = self.number(self.directories)
		if not address:
			return set()
		directory = self.offset(address)
		names = self.offset(self.number(directory + 32))
		return {self.text(self.offset(self.number(names + 4 * i))) for i in range(self.number(directory + 24))}
def read_pe(path):
	try:
		return PeFile(path)
	except (OSError, ValueError, IndexError):
		return None
def disc_file(source, name, cache):
	#Finds a file on the Windows XP disc, which keeps most files compressed, like ntoskrnl.ex_, or inside cabinet files
	#Returns the path of the file, expanded into the folder in cache, or None if Windows XP doesn't have it
	import glob, subprocess
	if name in cache:
		return cache[name]
	path = find(source, name)
	if not path:
		compressed = find(source, name[:-1] + '_')
		#Service pack files replace the original ones, so the service pack cabinets are searched before driver.cab
		cabinets = sorted(glob.glob(os.path.join(source, '[sS][pP]*.[cC][aA][bB]')), reverse=True) + [find(source, 'driver.cab')]
		for archive, options in [(compressed, [])] + [(cabinet, ['-F', name]) for cabinet in cabinets]:
			if archive:
				subprocess.run(['cabextract', '-q', '-d', cache['folder']] + options + [archive], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
				path = find(cache['folder'], name)
				if path:
					break
	cache[name] = path
	return path
def missing_functions(driver, source):
	#Returns what the driver needs that Windows XP doesn't have, checked against the files on the Windows XP disc
	#A driver can't load if any file or function it uses is missing, like storport.sys, which 32-bit Windows XP doesn't have
	import tempfile
	missing = []
	with tempfile.TemporaryDirectory() as folder:
		cache = {'folder': folder}
		for module, names in driver.imports().items():
			path = disc_file(source, module, cache)
			pe = read_pe(path) if path else None
			if not pe:
				missing.append(module)
				continue
			exports = pe.exports()
			missing += ['%s from %s' % (name, module) for name in names if name not in exports]
	return missing
def find_driver_file(inf, filename, platform, source=None):
	#Finds the driver file in the INF's folder, using the folders the INF names first, and then any folder below it
	folder = os.path.dirname(inf.path)
	suffix = {'I386': '.x86', 'AMD64': '.amd64'}[platform]
	disks = {}
	for section in ('SourceDisksNames' + suffix, 'SourceDisksNames'):
		for key, fields in inf.entries(section):
			if key is not None and key.strip() not in disks:
				disks[key.strip()] = fields[3] if len(fields) > 3 else ''
	candidates = []
	for section in ('SourceDisksFiles' + suffix, 'SourceDisksFiles'):
		for key, fields in inf.entries(section):
			if key and key.lower() == filename.lower():
				subdir = disks.get(fields[0] if fields else '', '') + '\\' + (fields[1] if len(fields) > 1 else '')
				candidates.append(find(folder, subdir + '\\' + filename))
	for dirpath, dirs, files in sorted(os.walk(folder)):
		dirs.sort()
		candidates.append(find(dirpath, filename))
	found = [path for path in candidates if path and os.path.isfile(path)]
	if not found:
		raise DriverError('%s: the driver file %s is missing' % (inf.path, filename))
	machine = PLATFORMS[platform][2]
	files = [(path, read_pe(path)) for path in found]
	matching = [(path, pe) for path, pe in files if pe and pe.machine == machine]
	if not matching:
		pe = next((pe for path, pe in files if pe), None)
		if pe:
			other = [p for p in PLATFORMS if PLATFORMS[p][2] == pe.machine]
			raise DriverError('%s: %s is for %s Windows, not %s Windows XP' % (inf.path, filename, PLATFORMS[other[0]][3] if other else 'another kind of', PLATFORMS[platform][3]))
		raise DriverError('%s: %s is not a valid driver file' % (inf.path, filename))
	#Drivers often say they're for a newer Windows version even when they work on Windows XP, so what the driver uses is checked instead
	if source:
		for path, pe in matching:
			missing = missing_functions(pe, source)
			if not missing:
				return path
		raise DriverError('%s: %s needs %s, which Windows XP does not have' % (inf.path, filename, ', '.join(missing[:3]) + (' and %d more' % (len(missing) - 3) if len(missing) > 3 else '')))
	return matching[0][0]
def read_driver(inf, platform, ids, source=None):
	#Returns everything needed to install a storage driver for the controller, or raises DriverError if it can't be used
	match = match_device(inf, platform, ids)
	if not match:
		return None
	section = install_section(inf, match[1], platform)
	if not section:
		raise DriverError('%s: the install section %s is missing' % (inf.path, match[1]))
	services = [fields for key, fields in inf.entries(section + '.Services') if key and key.lower() == 'addservice' and len(fields) > 2]
	if not services:
		raise DriverError('%s: no service is installed for this controller' % inf.path)
	#The service with flag 2 is the one that runs the device
	service = next((fields for fields in services if (int(fields[1] or '0', 0) & 2)), services[0])
	settings = inf.values(service[2])
	binary = (settings.get('servicebinary') or [''])[0]
	if not binary:
		raise DriverError('%s: the service has no driver file' % inf.path)
	filename = re.split(r'[\\/]', binary)[-1]
	return {'rank': match[0], 'hwid': match[2], 'service': service[0], 'settings': settings, 'file': find_driver_file(inf, filename, platform, source),
		'filename': filename, 'class': storage_class(inf), 'addreg': [name for fields in [settings.get('addreg', [])] for name in fields if name]}
def hardware_ids(address):
	#Builds the hardware IDs Windows gives the PCI device, most specific first, followed by its compatible IDs
	def read(name):
		with open('/sys/bus/pci/devices/%s/%s' % (address, name)) as f:
			return int(f.read().strip(), 16)
	vendor, device, cls = read('vendor'), read('device'), read('class')
	base = 'PCI\\VEN_%04X&DEV_%04X' % (vendor, device)
	subsys = '&SUBSYS_%04X%04X' % (read('subsystem_device'), read('subsystem_vendor'))
	rev = '&REV_%02X' % read('revision')
	cc6, cc4 = '&CC_%06X' % cls, '&CC_%04X' % (cls >> 8)
	hardware = [base + subsys + rev, base + subsys, base + rev, base, base + cc6, base + cc4]
	compatible = ['PCI\\VEN_%04X%s' % (vendor, cc6), 'PCI\\VEN_%04X%s' % (vendor, cc4), 'PCI\\VEN_%04X' % vendor, 'PCI' + cc6.replace('&', '\\'),
		'PCI' + cc4.replace('&', '\\')]
	return hardware, compatible
def find_storage_driver(folder, platform, address, source):
	#Searches a folder and everything below it for the best storage driver for the controller
	hardware, compatible = hardware_ids(address)
	ids = hardware + compatible
	best, problems, storage, other = None, [], 0, PLATFORMS.keys() - {platform}
	for dirpath, dirs, files in sorted(os.walk(folder)):
		dirs.sort()
		for name in sorted(files):
			if not name.lower().endswith('.inf'):
				continue
			try:
				inf = Inf(os.path.join(dirpath, name))
			except OSError:
				continue
			if not storage_class(inf):
				continue
			storage += 1
			try:
				driver = read_driver(inf, platform, ids, source)
			except DriverError as error:
				problems.append(str(error))
				continue
			if driver is None:
				#Tell the user when the driver is for this controller, but only for the other edition of Windows XP
				if match_device(inf, platform, ids, newer=True):
					problems.append('%s: this driver is for a newer version of Windows, not Windows XP' % inf.path)
				elif any(match_device(inf, p, ids, newer=True) for p in other):
					problems.append('%s: this driver is not for %s Windows XP' % (inf.path, PLATFORMS[platform][3]))
				continue
			if best is None or driver['rank'] < best[0]:
				best = (driver['rank'], inf.path)
	if best:
		print(best[1])
		return 0
	if problems:
		print('Error: No usable storage driver for this controller was found in %s' % folder, file=sys.stderr)
		for problem in problems[:5]:
			print(problem, file=sys.stderr)
	elif storage:
		print('Error: None of the storage drivers in %s are for this controller, %s' % (folder, hardware[3]), file=sys.stderr)
	else:
		print('Error: %s does not contain any storage drivers' % folder, file=sys.stderr)
	return 1
def open_system(root, write=True):
	import hivex
	h = hivex.Hivex(find(root, 'WINDOWS/system32/config/system'), write=write)
	#Text mode Setup leaves Current at 0, so the control set Windows boots with is the default one
	select = h.node_get_child(h.root(), 'Select')
	default = int.from_bytes(h.value_value(h.node_get_value(select, 'Default'))[1][:4], 'little')
	return h, h.node_get_child(h.root(), 'ControlSet%03d' % default)
def key(h, node, path):
	#Opens a registry key below node, creating any part of the path that's missing
	for part in [p for p in path.split('\\') if p]:
		node = h.node_get_child(node, part) or h.node_add_child(node, part)
	return node
def string(text):
	return (text + '\0').encode('utf-16le')
def dword(number):
	return (number & 0xffffffff).to_bytes(4, 'little')
def set_value(h, node, name, valuetype, data):
	h.node_set_value(node, {'key': name, 't': valuetype, 'value': data})
def add_critical_device(h, controlset, hwid, service, classguid):
	#The critical device database tells Windows which driver to start for a device it hasn't installed yet
	#Without it, Windows XP can't start the driver for this computer's disk controller and stops with error 0x7B
	device = key(h, controlset, 'Control\\CriticalDeviceDatabase\\' + hwid.lower().replace('\\', '#'))
	set_value(h, device, 'Service', 1, string(service))
	set_value(h, device, 'ClassGUID', 1, string(classguid))
def add_root_bus(h, controlset):
	#Text mode Setup only records the devices QEMU has, and QEMU's PCI root bridge is PNP0A03
	#Most real computers have a PCI Express root bridge, PNP0A08, which Windows XP then sees as a new device with no driver
	#Without the PCI bus driver, Windows XP never finds the disk controller and stops with error 0x7B, so both are listed here
	#Every PCI root bridge also has PNP0A03 as its compatible ID, which is what Windows XP installs the PCI bus driver for
	for hwid in ('ACPI\\PNP0A03', '*PNP0A03', 'ACPI\\PNP0A08', '*PNP0A08'):
		add_critical_device(h, controlset, hwid, 'pci', '{4D36E97D-E325-11CE-BFC1-08002BE10318}')
def add_registry(h, node, inf, section):
	#Applies the HKR lines of an AddReg section to a registry key, the same way Windows installs them
	for keyname, fields in inf.entries(section):
		if keyname is not None or len(fields) < 2 or fields[0].upper() != 'HKR':
			continue
		target = key(h, node, fields[1])
		flags = int(fields[3] or '0', 0) if len(fields) > 3 else 0
		#Flag 0x10 only creates the key, and flag 0x4 deletes a value
		if flags & 0x14 or len(fields) < 3:
			continue
		data = fields[4:]
		valuetype = flags & 0xffff0001
		if valuetype == 0x10001:
			set_value(h, target, fields[2], 4, dword(int(data[0] or '0', 0) if data else 0))
		elif valuetype == 0x10000:
			set_value(h, target, fields[2], 7, ''.join(d + '\0' for d in data if d).encode('utf-16le') + b'\0\0')
		elif valuetype == 0x20000:
			set_value(h, target, fields[2], 2, string(data[0] if data else ''))
		elif valuetype == 0:
			set_value(h, target, fields[2], 1, string(data[0] if data else ''))
		else:
			#Binary values are a list of hex bytes, and custom types keep their type number in the upper half of the flags
			binary = bytes(int(d, 16) for d in data if d)
			set_value(h, target, fields[2], (flags >> 16) or 3, binary)
def install_storage_driver(root, platform, address, infpath):
	inf = Inf(infpath)
	hardware, compatible = hardware_ids(address)
	driver = read_driver(inf, platform, hardware + compatible)
	if not driver:
		raise DriverError('%s: no driver for this controller was found' % infpath)
	shutil.copyfile(driver['file'], os.path.join(find(root, 'WINDOWS/system32/drivers'), driver['filename']))
	h, controlset = open_system(root)
	service = key(h, controlset, 'Services\\' + driver['service'])
	settings = driver['settings']
	def number(name, default):
		value = (settings.get(name) or [''])[0]
		return int(value, 0) if value else default
	set_value(h, service, 'Type', 4, dword(number('servicetype', 1)))
	#Start type 0 loads the driver with the kernel, which the driver for the boot disk needs
	set_value(h, service, 'Start', 4, dword(0))
	set_value(h, service, 'ErrorControl', 4, dword(number('errorcontrol', 1)))
	set_value(h, service, 'ImagePath', 2, string('system32\\DRIVERS\\' + driver['filename']))
	if settings.get('loadordergroup') and settings['loadordergroup'][0]:
		set_value(h, service, 'Group', 1, string(settings['loadordergroup'][0]))
	#Many storage drivers need these values, like Parameters\PnpInterface, before Windows will start them
	for section in driver['addreg']:
		add_registry(h, service, inf, section)
	for hwid in dict.fromkeys([driver['hwid']] + hardware[:4]):
		add_critical_device(h, controlset, hwid, driver['service'], driver['class'])
	add_root_bus(h, controlset)
	h.commit(None)
	print('Installed %s as the boot driver for %s' % (driver['filename'], driver['hwid']))
def install_ide_driver(root, address, txtsetup):
	#Windows XP has drivers for IDE controllers, but text mode Setup only turns on the one for QEMU's controller
	#TXTSETUP.SIF lists which driver Setup uses for each controller, and pciide works with any standard IDE controller
	hardware, compatible = hardware_ids(address)
	database = {key.upper(): fields[0].lower() for key, fields in Inf(txtsetup).entries('HardwareIdsDatabase') if key and fields}
	service = next((database[hwid] for hwid in hardware + compatible if hwid in database), 'pciide')
	h, controlset = open_system(root)
	node = h.node_get_child(h.node_get_child(controlset, 'Services'), service)
	if not node:
		node = key(h, controlset, 'Services\\' + service)
		set_value(h, node, 'Type', 4, dword(1))
		set_value(h, node, 'ErrorControl', 4, dword(1))
		set_value(h, node, 'Group', 1, string('System Bus Extender'))
	set_value(h, node, 'Start', 4, dword(0))
	hdc = STORAGE_CLASSES['hdc']
	for hwid in hardware[:4]:
		add_critical_device(h, controlset, hwid, service, hdc)
	#The IDE channels of the new controller need atapi, which is the driver for the disks themselves
	for hwid in ('Primary_IDE_Channel', 'Secondary_IDE_Channel', '*PNP0600'):
		add_critical_device(h, controlset, hwid, 'atapi', hdc)
	add_root_bus(h, controlset)
	h.commit(None)
	print(service)
def copy_drivers(root, sources):
	#Windows XP only searches the exact folders in DevicePath, not the folders below them, so every folder with an INF is listed
	#Each folder with an INF is copied to \drivers\1, \drivers\2 and so on, which keeps DevicePath short
	#A folder with an INF inside one that was already copied is listed by its path inside the copy, so drivers that use
	#their own subfolders still find them
	destination = os.path.join(root, 'drivers')
	os.makedirs(destination, exist_ok=True)
	paths, number, failed = [], 0, 0
	for source in sources:
		folders = sorted(dirpath for dirpath, dirs, files in os.walk(source) if any(name.lower().endswith('.inf') for name in files))
		copied = []
		for folder in folders:
			parent = next((entry for entry in copied if folder == entry[0] or folder.startswith(entry[0] + os.sep)), None)
			if parent is None:
				number += 1
				try:
					shutil.copytree(folder, os.path.join(destination, str(number)))
				except (OSError, shutil.Error) as error:
					print('Warning: Could not copy %s: %s' % (folder, error), file=sys.stderr)
					failed += 1
					continue
				parent = (folder, number)
				copied.append(parent)
			relative = os.path.relpath(folder, parent[0])
			paths.append('%SystemDrive%\\drivers\\' + str(parent[1]) + ('' if relative == '.' else '\\' + relative.replace(os.sep, '\\')))
	import hivex
	h = hivex.Hivex(find(root, 'WINDOWS/system32/config/software'), write=True)
	node = key(h, h.root(), 'Microsoft\\Windows\\CurrentVersion')
	devicepath = ';'.join(['%SystemRoot%\\inf'] + paths)
	set_value(h, node, 'DevicePath', 2, string(devicepath))
	h.commit(None)
	print('Copied %d driver folders, and added %d folders to the driver search path' % (number - failed, len(paths)))
	if len(devicepath) > 4096:
		print('Warning: The driver search path is %d characters long, so Windows XP may not search all of it' % len(devicepath), file=sys.stderr)
	return 2 if failed else 0
def main(args):
	try:
		if args[:1] == ['find'] and len(args) == 5:
			return find_storage_driver(*args[1:])
		elif args[:1] == ['storage'] and len(args) == 5:
			install_storage_driver(*args[1:])
		elif args[:1] == ['ide'] and len(args) == 4:
			install_ide_driver(*args[1:])
		elif args[:1] == ['drivers'] and len(args) >= 3:
			return copy_drivers(args[1], args[2:])
		else:
			print('Error: invalid usage', file=sys.stderr)
			return 1
	except DriverError as error:
		print('Error: %s' % error, file=sys.stderr)
		return 1
	return 0
sys.exit(main(sys.argv[1:]))
