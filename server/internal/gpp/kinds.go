package gpp

import (
	"errors"
	"fmt"
	"strings"
)

// The preference types EasyRMM can start from nothing, and the class identifiers of their elements. Every value here is copied from
// Microsoft's open specification [MS-GPPREF]:
//
//   - the outer element and inner element names and their clsid values: section 2.2.1.1.2 "Outer and Inner Element Names and CLSIDs"
//     (https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-gppref/12512ed6-0632-4e90-a112-d3d2cd41df6c);
//   - the file's path under "<gpo path>\Preferences": section 2.2.1 "Preferences Policy Message Syntax"
//     (https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-gppref/d315342d-41c0-47e3-ab96-7039eb91f5b4);
//   - the attributes every item has (clsid, name, status, changed, uid, disabled and the rest): section 2.2.1.1.3 "Common XML Attributes"
//     (https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-gppref/55d49337-d652-4268-95b2-cfdf21e99ca4).
//
// Scheduled Tasks, Folder Options, Power Options, Internet Settings, Network Options, Start Menu and Regional Options follow (the same
// sections; their examples in section 4.2 are the shape the tests use). Their properties are attributes, or nested XML (a task's
// triggers, a TaskV2's task, the Internet Settings' values), which this package keeps as an element tree (nested.go). Control Panel has
// no settings the specification names, so it is not offered.

// ItemKind is an inner element a type holds.
type ItemKind struct {
	Name  string `json:"name"`
	CLSID string `json:"clsid"`
}

// Kind is a preference type: its file and its elements.
type Kind struct {
	Key   string     `json:"key"`
	Label string     `json:"label"`
	Dir   string     `json:"dir"`
	File  string     `json:"file"`
	Outer string     `json:"outer"`
	CLSID string     `json:"clsid"`
	Items []ItemKind `json:"items"`
	// UserOnly is set for a type the specification says applies to users only (Drive Maps).
	UserOnly bool `json:"userOnly,omitempty"`
}

// Kinds is the table, in the order the console lists it.
var Kinds = []Kind{
	{Key: "Drives", Label: "Drive maps", Dir: "Drives", File: "Drives.xml", Outer: "Drives", CLSID: "{8FDDCC1A-0C3C-43cd-A6B4-71A6DF20DA8C}", UserOnly: true,
		Items: []ItemKind{{"Drive", "{935D1B74-9CB8-4e3c-9914-7DD559B7A417}"}}},
	{Key: "Printers", Label: "Printers", Dir: "Printers", File: "Printers.xml", Outer: "Printers", CLSID: "{1F577D12-3D1B-471e-A1B7-060317597B9C}",
		Items: []ItemKind{{"SharedPrinter", "{9A5E9697-9095-436d-A0EE-4D128FDFBCE5}"}, {"PortPrinter", "{C3A739D2-4A44-401e-9F9D-88E5E77DFB3E}"}, {"LocalPrinter", "{F08996D5-568B-45f5-BB7A-D3FB1E370B0A}"}}},
	{Key: "Files", Label: "Files", Dir: "Files", File: "Files.xml", Outer: "Files", CLSID: "{215B2E53-57CE-475c-80FE-9EEC14635851}",
		Items: []ItemKind{{"File", "{50BE44C8-567A-4ed1-B1D0-9234FE1F38AF}"}}},
	{Key: "Folders", Label: "Folders", Dir: "Folders", File: "Folders.xml", Outer: "Folders", CLSID: "{77CC39E7-3D16-4f8f-AF86-EC0BBEE2C861}",
		Items: []ItemKind{{"Folder", "{07DA02F5-F9CD-4397-A550-4AE21B6B4BD3}"}}},
	{Key: "EnvironmentVariables", Label: "Environment variables", Dir: "EnvironmentVariables", File: "EnvironmentVariables.xml", Outer: "EnvironmentVariables", CLSID: "{BF141A63-327B-438a-B9BF-2C188F13B7AD}",
		Items: []ItemKind{{"EnvironmentVariable", "{78570023-8373-4a19-BA80-2F150738EA19}"}}},
	{Key: "IniFiles", Label: "Ini files", Dir: "IniFiles", File: "IniFiles.xml", Outer: "IniFiles", CLSID: "{694C651A-08F2-47fa-A427-34C4F62BA207}",
		Items: []ItemKind{{"Ini", "{EEFACE84-D3D8-4680-8D4B-BF103E759448}"}}},
	{Key: "Shortcuts", Label: "Shortcuts", Dir: "Shortcuts", File: "Shortcuts.xml", Outer: "Shortcuts", CLSID: "{872ECB34-B2EC-401b-A585-D32574AA90EE}",
		Items: []ItemKind{{"Shortcut", "{4F2F7C55-2790-433e-8127-0739D1CFA327}"}}},
	{Key: "NetworkShares", Label: "Network shares", Dir: "NetworkShares", File: "NetworkShares.xml", Outer: "NetworkShareSettings", CLSID: "{520870D8-A6E7-47e8-A8D8-E6A4E76EAEC2}",
		Items: []ItemKind{{"NetShare", "{2888C5E7-94FC-4739-90AA-2C1536D68BC0}"}}},
	{Key: "Services", Label: "Services", Dir: "Services", File: "Services.xml", Outer: "NTServices", CLSID: "{2CFB484A-4E96-4b5d-A0B6-093D2F91E6AE}",
		Items: []ItemKind{{"NTService", "{AB6F0B67-341F-4e51-92F9-005FBFBA1A43}"}}},
	{Key: "Groups", Label: "Local users and groups", Dir: "Groups", File: "Groups.xml", Outer: "Groups", CLSID: "{3125E937-EB16-4b4c-9934-544FC6D24D26}",
		Items: []ItemKind{{"User", "{DF5F1855-51E5-4d24-8B1A-D9BDE98BA1D1}"}, {"Group", "{6D4A79E4-529C-4481-ABD0-F5BD7EA93BA7}"}}},
	{Key: "DataSources", Label: "Data sources", Dir: "DataSources", File: "DataSources.xml", Outer: "DataSources", CLSID: "{380F820F-F21B-41ac-A3CC-24D4F80F067B}",
		Items: []ItemKind{{"DataSource", "{5C209626-D820-4d69-8D50-1FACD6214488}"}}},
	{Key: "Devices", Label: "Devices", Dir: "Devices", File: "Devices.xml", Outer: "Devices", CLSID: "{4DD26924-3F32-47aa-BF33-36D51BD1E54E}",
		Items: []ItemKind{{"Device", "{2E1C95D0-85FB-403a-A57C-A508854FB7C8}"}}},
	{Key: "Registry", Label: "Registry items", Dir: "Registry", File: "Registry.xml", Outer: "RegistrySettings", CLSID: "{A3CCFC41-DFDB-43a5-8D26-0FE8B954DA51}",
		Items: []ItemKind{{"Registry", "{9CD4B2F4-923D-47f5-A062-E897DD1DAD50}"}}},
	{Key: "Applications", Label: "Applications", Dir: "Applications", File: "Applications.xml", Outer: "Applications", CLSID: "{16DB8EC4-EBFC-4958-98EE-712E9DD3A966}",
		Items: []ItemKind{{"Application", "{C8535E2E-148D-494d-8E9A-71FC46649B5E}"}}},
	{Key: "ScheduledTasks", Label: "Scheduled tasks", Dir: "ScheduledTasks", File: "ScheduledTasks.xml", Outer: "ScheduledTasks", CLSID: "{CC63F200-7309-4ba0-B154-A71CD118DBCC}",
		Items: []ItemKind{{"TaskV2", "{D8896631-B747-47a7-84A6-C155337F3BC8}"}, {"ImmediateTaskV2", "{9756B581-76EC-4169-9AFC-0CA8D43ADB5F}"},
			{"Task", "{2DEECB1C-261F-4e13-9B21-16FB83BC03BD}"}, {"ImmediateTask", "{9F030D12-DDA3-4C26-8548-B7CE9151166A}"}}},
	{Key: "FolderOptions", Label: "Folder options", Dir: "FolderOptions", File: "FolderOptions.xml", Outer: "FolderOptions", CLSID: "{8AB5F5D7-F676-48ab-A94E-1186E120EFDC}", UserOnly: true,
		Items: []ItemKind{{"GlobalFolderOptionsVista", "{DBF1E3CD-4CA2-407c-BE84-5F67D3BE754D}"}, {"GlobalFolderOptions", "{E7632293-E3FC-4fee-9CD3-584C95D8D2A0}"},
			{"OpenWith", "{100B9C09-906A-4f5a-9C41-1BD98B6CA022}"}, {"FileType", "{580C4D3B-7A89-44d0-92D2-C105702C7BD0}"}}},
	{Key: "PowerOptions", Label: "Power options", Dir: "PowerOptions", File: "PowerOptions.xml", Outer: "PowerOptions", CLSID: "{7B0F9381-C3B8-4525-8167-87349B671D94}",
		Items: []ItemKind{{"GlobalPowerOptionsV2", "{2B130A62-fc14-4572-91C3-5435C6A0C3FC}"}, {"GlobalPowerOptions", "{46D0DCC4-FC14-48fb-829B-854868C7DC16}"},
			{"PowerScheme", "{DE828AFA-7E71-480e-8081-5447CBE87754}"}}},
	{Key: "InternetSettings", Label: "Internet settings", Dir: "InternetSettings", File: "InternetSettings.xml", Outer: "InternetSettings", CLSID: "{B611EB48-F531-42cd-A1F6-5E0D015377BA}", UserOnly: true,
		Items: []ItemKind{{"Internet", "{8C0FE68F-E8A2-4f17-99E7-C6EFED208917}"}, {"IE7", "{683F7AD7-E782-4232-8A6D-F22431F12DB5}"}}},
	{Key: "NetworkOptions", Label: "Network options", Dir: "NetworkOptions", File: "NetworkOptions.xml", Outer: "NetworkOptions", CLSID: "{09686AD1-5D80-48ee-A940-690A6DF02A90}",
		Items: []ItemKind{{"VPN", "{0532F359-3205-4d32-ADB7-9AEC6402BECF}"}, {"DUN", "{9B0D030D-9396-49c1-8DEF-08B35B5BB79E}"}}},
	{Key: "StartMenu", Label: "Start menu", Dir: "StartMenuTaskbar", File: "StartMenuTaskbar.xml", Outer: "StartMenuTaskbar", CLSID: "{4C4059E4-2F6E-4630-9CB8-5D9A89252C3B}", UserOnly: true,
		Items: []ItemKind{{"StartMenuVista", "{8B03851A-1210-4621-80B6-C334A4F1C941}"}, {"StartMenu", "{F722CC65-E38A-496b-BA76-49EBF9571415}"}}},
	{Key: "Regional", Label: "Regional options", Dir: "RegionalOptions", File: "RegionalOptions.xml", Outer: "Regional", CLSID: "{BDBA23C2-DE02-434e-8D89-13E53CB6710B}", UserOnly: true,
		Items: []ItemKind{{"RegionalOptions", "{C126A328-BECF-4acc-BA8D-C9C7F6B84E49}"}}},
}

// FindKind returns the type with a key.
func FindKind(key string) (Kind, bool) {
	for _, k := range Kinds {
		if k.Key == key {
			return k, true
		}
	}
	return Kind{}, false
}

// KindOf returns the type whose outer element a file has, by its element name and class identifier.
func KindOf(f *File) (Kind, bool) {
	id, _ := f.Root.Get("clsid")
	for _, k := range Kinds {
		if k.Outer == f.Root.Name && strings.EqualFold(k.CLSID, id) {
			return k, true
		}
	}
	return Kind{}, false
}

// Path is where the type's file is, under the GPO's tree, for a side ("Machine" or "User").
func (k Kind) Path(side string) string { return side + "/Preferences/" + k.Dir + "/" + k.File }

func (k Kind) item(name string) (ItemKind, bool) {
	for _, i := range k.Items {
		if i.Name == name {
			return i, true
		}
	}
	return ItemKind{}, false
}

// NewFile is an empty preferences file of a type: the outer element with its class identifier.
func NewFile(k Kind) *File {
	return &File{
		Decl: `<?xml version="1.0" encoding="utf-8"?>`,
		Root: &Node{Name: k.Outer, Attrs: []Attr{{Name: "clsid", Value: k.CLSID}}},
	}
}

// Add appends a new item of an inner kind of the file's type, with the given identifier. The item has the class identifier of the
// specification, the name, the "changed" stamp and a Properties element with the given attributes (the specification's attributes are
// the item's; this package does not check which one a kind takes). A password attribute is refused, like everywhere in this package.
func (f *File) Add(kind, uid, name string, props []Attr, disabled bool, filters []Filter) error {
	k, ok := KindOf(f)
	if !ok {
		return errors.New("this file is not one of the preference types EasyRMM can add to")
	}
	ik, ok := k.item(kind)
	if !ok {
		return fmt.Errorf("%s does not hold %q items", k.Label, kind)
	}
	if !uidRe.MatchString(uid) {
		return errors.New("that is not an identifier")
	}
	if f.count() >= MaxItems {
		return fmt.Errorf("a file holds at most %d items", MaxItems)
	}
	if name == "" || len(name) > 255 || strings.ContainsAny(name, "\r\n\x00") {
		return errors.New("an item needs a name of up to 255 characters")
	}
	if msg := CheckAttrs(props, 60); msg != "" {
		return errors.New(msg)
	}
	if msg := CheckFilters(filters, 0); msg != "" {
		return errors.New(msg)
	}
	item := &Node{Name: ik.Name, Attrs: []Attr{{Name: "clsid", Value: ik.CLSID}, {Name: "name", Value: name}, {Name: "status", Value: name}}}
	item.Set("uid", strings.ToUpper(uid))
	if disabled {
		item.Set("disabled", "1")
	}
	f.touch(item)
	item.Children = append(item.Children, &Node{Name: "Properties", Attrs: append([]Attr(nil), props...)})
	if len(filters) > 0 {
		fl := &Node{Name: "Filters"}
		for _, x := range filters {
			fl.Children = append(fl.Children, filterNode(x))
		}
		item.Children = append(item.Children, fl)
	}
	f.Root.Children = append(f.Root.Children, item)
	return nil
}
