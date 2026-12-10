package office

import (
	"path"
	"strconv"
	"strings"
)

// The "From EasyRMM" source: the server keeps a copy of the Click-to-Run
// payload of one channel build, and the agent stages it on the computer for the
// Office Deployment Tool (SourcePath is then a local folder, which Learn's
// Configuration options documents; an HTTP SourcePath is not documented).
//
// The file names below are the layout `setup.exe /download` writes and
// Microsoft's CDN serves (read from officecdn.microsoft.com on 2026-12-10):
//
//	Office/Data/v64.cab                           build list
//	Office/Data/v64_<build>.cab                   build descriptor
//	Office/Data/<build>/i640.cab, s640.cab        base manifests
//	Office/Data/<build>/stream.x64.x-none.dat     language-neutral payload (about 2.9 GB)
//	Office/Data/<build>/stream.x64.<culture>.dat  one language (about 0.3 GB)
//	Office/Data/<build>/i64<lcid>.cab, s64<lcid>.cab  language manifests, where the CDN has them
//
// A file the CDN does not have is skipped (Optional); the Office Deployment
// Tool reads whatever is missing from Microsoft's CDN itself (AllowCdnFallback),
// and checks every file it installs against hashes inside the manifests, so a
// partial or odd copy can never produce a broken install.

// CDNBase is where the Click-to-Run payload is served.
const CDNBase = "https://officecdn.microsoft.com/pr/"

// cdnFolders maps a channel to its CDN folder (the same table as the device
// script's $script:Channels).
var cdnFolders = map[string]string{
	"Current":           "492350f6-3a01-4f97-b9c0-c7c6ddf67d60",
	"MonthlyEnterprise": "55336b82-a18d-4dd6-b5f6-9e5095c314a6",
	"SemiAnnual":        "7ffbc6bf-bc32-4f92-8982-f9dd17fd3114",
	"CurrentPreview":    "64256afe-f5d9-4f86-8936-8840a6a4f5be",
	"SemiAnnualPreview": "b8f9b850-328d-4355-9145-c59439a0c4cf",
	"PerpetualVL2024":   "7983bac0-e531-40cf-be00-fd24fe66619c",
	"PerpetualVL2021":   "5030841d-c919-4594-8d2d-84ae4f96e58e",
}

// CDNFolder returns the channel's CDN folder, or "" for an unknown channel.
func CDNFolder(channel string) string { return cdnFolders[channel] }

// lcids are the Windows language IDs the CDN names language manifests with
// (decimal, `i64<lcid>.cab`). Of the 95 languages probed on 2026-12-10, these
// have the manifests; the others are carried by their stream alone.
var lcids = map[string]int{
	"ar-sa": 1025, "bg-bg": 1026, "zh-tw": 1028, "cs-cz": 1029, "da-dk": 1030, "de-de": 1031, "el-gr": 1032,
	"en-us": 1033, "fi-fi": 1035, "fr-fr": 1036, "he-il": 1037, "hu-hu": 1038, "it-it": 1040, "ja-jp": 1041,
	"ko-kr": 1042, "nl-nl": 1043, "nb-no": 1044, "pl-pl": 1045, "pt-br": 1046, "ro-ro": 1048, "ru-ru": 1049,
	"hr-hr": 1050, "sk-sk": 1051, "sv-se": 1053, "th-th": 1054, "tr-tr": 1055, "id-id": 1057, "uk-ua": 1058,
	"sl-si": 1060, "et-ee": 1061, "lv-lv": 1062, "lt-lt": 1063, "vi-vn": 1066, "hi-in": 1081, "kk-kz": 1087,
	"ms-my": 1086, "en-gb": 2057, "es-mx": 2058, "zh-cn": 2052, "pt-pt": 2070, "fr-ca": 3084, "es-es": 3082,
	"sr-latn-rs": 9242,
}

// PayloadFile is one file of a payload.
type PayloadFile struct {
	// Name is the path below the payload folder, with forward slashes
	// ("Office/Data/16.0.1.2/i640.cab").
	Name string `json:"name"`
	// Optional files are skipped when the CDN does not have them.
	Optional bool `json:"optional,omitempty"`
}

// PayloadArch is the folder suffix and stream name of an edition ("64" or
// "32"): "64"/"x64" or "32"/"x86".
func PayloadArch(edition string) (bits, stream string) {
	if edition == "32" {
		return "32", "x86"
	}
	return "64", "x64"
}

// PayloadFiles lists the files of one build, for an edition ("64" or "32")
// and languages. It refuses a build that is not a 16.0.n.n version and a
// language that is not offered.
func PayloadFiles(edition, build string, langs []string) ([]PayloadFile, bool) {
	if !versionRe.MatchString(build) || len(langs) == 0 || len(langs) > MaxLanguages {
		return nil, false
	}
	bits, stream := PayloadArch(edition)
	data := "Office/Data/"
	b := data + build + "/"
	files := []PayloadFile{
		{Name: data + "v" + bits + ".cab"},
		{Name: data + "v" + bits + "_" + build + ".cab"},
		{Name: b + "i" + bits + "0.cab"},
		{Name: b + "s" + bits + "0.cab"},
		{Name: b + "stream." + stream + ".x-none.dat"},
	}
	seen := map[string]bool{}
	for _, l := range langs {
		lang, ok := LanguageByID(l)
		if !ok || seen[lang.ID] {
			return nil, false
		}
		seen[lang.ID] = true
		if n, ok := lcids[lang.ID]; ok {
			files = append(files,
				PayloadFile{Name: b + "i" + bits + strconv.Itoa(n) + ".cab", Optional: true},
				PayloadFile{Name: b + "s" + bits + strconv.Itoa(n) + ".cab", Optional: true})
		}
		files = append(files, PayloadFile{Name: b + "stream." + stream + "." + lang.ID + ".dat"})
	}
	return files, true
}

// ValidPayloadName reports whether name is a relative payload path an agent
// may be handed: only the layout above, forward slashes, no dot-dot.
func ValidPayloadName(name string) bool {
	if !strings.HasPrefix(name, "Office/Data/") || len(name) > 160 || path.Clean(name) != name {
		return false
	}
	for _, r := range name {
		ok := r >= 'a' && r <= 'z' || r >= 'A' && r <= 'Z' || r >= '0' && r <= '9' || r == '.' || r == '-' || r == '_' || r == '/'
		if !ok {
			return false
		}
	}
	return true
}
