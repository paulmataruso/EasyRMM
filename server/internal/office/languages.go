package office

import "strings"

// Language is a display language for Office.
type Language struct {
	// ID is the culture code as the ODT takes it, lower case.
	ID   string `json:"id"`
	Name string `json:"name"`
	// NoAddon is true for the three languages Microsoft says are not
	// available in Project or Visio.
	NoAddon bool `json:"noAddon,omitempty"`
}

// MaxLanguages bounds how many languages one job may install.
const MaxLanguages = 10

// languages. Source: "Overview of deploying languages for Microsoft 365
// Apps", section "Languages, culture codes, and companion proofing
// languages", https://learn.microsoft.com/en-us/microsoft-365-apps/deploy/overview-deploying-languages-microsoft-365-apps
// (updated 2025-12-09, read 2026-12-07). The table's footnote: English UK,
// French Canada and Spanish Mexico need version 2108 or later and are not
// available in Project or Visio. The ODT's own "Configuration options" page
// says Project supports the same languages as Visio. The page is about
// Microsoft 365 Apps; the LTSC pages point at the same Language element, so the
// list is used for all families. MatchOS, MatchInstalled and MatchPreviousMSI
// are not offered: a job names its languages.
var languages = []Language{
	{ID: "af-za", Name: "Afrikaans"}, {ID: "sq-al", Name: "Albanian"}, {ID: "ar-sa", Name: "Arabic"},
	{ID: "hy-am", Name: "Armenian"}, {ID: "as-in", Name: "Assamese"}, {ID: "az-latn-az", Name: "Azerbaijani (Latin)"},
	{ID: "bn-bd", Name: "Bangla (Bangladesh)"}, {ID: "bn-in", Name: "Bangla (India)"}, {ID: "eu-es", Name: "Basque"},
	{ID: "bs-latn-ba", Name: "Bosnian (Latin)"}, {ID: "bg-bg", Name: "Bulgarian"}, {ID: "ca-es", Name: "Catalan"},
	{ID: "ca-es-valencia", Name: "Catalan (Valencia)"}, {ID: "zh-cn", Name: "Chinese (Simplified)"},
	{ID: "zh-tw", Name: "Chinese (Traditional)"}, {ID: "hr-hr", Name: "Croatian"}, {ID: "cs-cz", Name: "Czech"},
	{ID: "da-dk", Name: "Danish"}, {ID: "nl-nl", Name: "Dutch"}, {ID: "en-us", Name: "English"},
	{ID: "en-gb", Name: "English (United Kingdom)", NoAddon: true}, {ID: "et-ee", Name: "Estonian"},
	{ID: "fi-fi", Name: "Finnish"}, {ID: "fr-fr", Name: "French"}, {ID: "fr-ca", Name: "French (Canada)", NoAddon: true},
	{ID: "gl-es", Name: "Galician"}, {ID: "ka-ge", Name: "Georgian"}, {ID: "de-de", Name: "German"},
	{ID: "el-gr", Name: "Greek"}, {ID: "gu-in", Name: "Gujarati"}, {ID: "ha-latn-ng", Name: "Hausa"},
	{ID: "he-il", Name: "Hebrew"}, {ID: "hi-in", Name: "Hindi"}, {ID: "hu-hu", Name: "Hungarian"},
	{ID: "is-is", Name: "Icelandic"}, {ID: "ig-ng", Name: "Igbo"}, {ID: "id-id", Name: "Indonesian"},
	{ID: "ga-ie", Name: "Irish"}, {ID: "xh-za", Name: "isiXhosa"}, {ID: "zu-za", Name: "isiZulu"},
	{ID: "it-it", Name: "Italian"}, {ID: "ja-jp", Name: "Japanese"}, {ID: "kn-in", Name: "Kannada"},
	{ID: "kk-kz", Name: "Kazakh"}, {ID: "rw-rw", Name: "Kinyarwanda"}, {ID: "sw-ke", Name: "KiSwahili"},
	{ID: "kok-in", Name: "Konkani"}, {ID: "ko-kr", Name: "Korean"}, {ID: "ky-kg", Name: "Kyrgyz"},
	{ID: "lv-lv", Name: "Latvian"}, {ID: "lt-lt", Name: "Lithuanian"}, {ID: "lb-lu", Name: "Luxembourgish"},
	{ID: "mk-mk", Name: "Macedonian"}, {ID: "ms-my", Name: "Malay (Latin)"}, {ID: "ml-in", Name: "Malayalam"},
	{ID: "mt-mt", Name: "Maltese"}, {ID: "mi-nz", Name: "Maori"}, {ID: "mr-in", Name: "Marathi"},
	{ID: "ne-np", Name: "Nepali"}, {ID: "nb-no", Name: "Norwegian Bokmal"}, {ID: "nn-no", Name: "Norwegian Nynorsk"},
	{ID: "or-in", Name: "Odia"}, {ID: "ps-af", Name: "Pashto"}, {ID: "fa-ir", Name: "Persian"},
	{ID: "pl-pl", Name: "Polish"}, {ID: "pt-pt", Name: "Portuguese (Portugal)"}, {ID: "pt-br", Name: "Portuguese (Brazil)"},
	{ID: "pa-in", Name: "Punjabi (Gurmukhi)"}, {ID: "ro-ro", Name: "Romanian"}, {ID: "rm-ch", Name: "Romansh"},
	{ID: "ru-ru", Name: "Russian"}, {ID: "gd-gb", Name: "Scottish Gaelic"}, {ID: "sr-cyrl-rs", Name: "Serbian (Cyrillic, Serbia)"},
	{ID: "sr-latn-rs", Name: "Serbian (Latin, Serbia)"}, {ID: "sr-cyrl-ba", Name: "Serbian (Cyrillic, Bosnia and Herzegovina)"},
	{ID: "nso-za", Name: "Sesotho sa Leboa"}, {ID: "tn-za", Name: "Setswana"}, {ID: "si-lk", Name: "Sinhala"},
	{ID: "sk-sk", Name: "Slovak"}, {ID: "sl-si", Name: "Slovenian"}, {ID: "es-es", Name: "Spanish"},
	{ID: "es-mx", Name: "Spanish (Mexico)", NoAddon: true}, {ID: "sv-se", Name: "Swedish"}, {ID: "ta-in", Name: "Tamil"},
	{ID: "tt-ru", Name: "Tatar (Cyrillic)"}, {ID: "te-in", Name: "Telugu"}, {ID: "th-th", Name: "Thai"},
	{ID: "tr-tr", Name: "Turkish"}, {ID: "uk-ua", Name: "Ukrainian"}, {ID: "ur-pk", Name: "Urdu"},
	{ID: "uz-latn-uz", Name: "Uzbek (Latin)"}, {ID: "vi-vn", Name: "Vietnamese"}, {ID: "cy-gb", Name: "Welsh"},
	{ID: "wo-sn", Name: "Wolof"}, {ID: "yo-ng", Name: "Yoruba"},
}

// Languages returns a copy of the language table.
func Languages() []Language { return append([]Language(nil), languages...) }

// LanguageByID finds a language by its culture code, case-insensitively.
func LanguageByID(id string) (Language, bool) {
	id = strings.ToLower(id)
	for _, l := range languages {
		if l.ID == id {
			return l, true
		}
	}
	return Language{}, false
}
