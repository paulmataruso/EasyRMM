package dns

// pins are the SHA-256 of each embedded script (ADR-0073). Changing a script means changing its
// line here in the same reviewed change; a test and the catalog build check them.
var pins = map[string]string{
	"audit_events":         "1599aedb90bab40bb965fb95725dc9fb244e3d7a7929b2a9160d96204bf8c15e",
	"cache_clear":          "061e520a0c86515fa2feacf9bb188707258a48341f0a8a6cc0a1e6b6028187d4",
	"forwarders_set":       "6acdc5ab71c0aa43c89e104c4201121ad55b3ff2f5d63ecd0827ab26d377c7f9",
	"record_add":           "5059143ef7e6bdff08ce79b95e7dd1251f94a31f5459c021654cb1a77d4fc700",
	"record_list":          "37315f3530f77625a42025a3ac26d7c2051a6299056d403eb21f7475eaaa7277",
	"record_remove":        "74646ff689f1dec38b5b6864aa31186409a629e6de63f258557cc1598ee86126",
	"record_remove_all":    "ba6464462f6ae420cd551701873c860be9840f7c57340aef79b4c5c93665d20e",
	"record_set":           "13b9554cacb6ef356837ed88a101664683eeaa20a83b1ecaead2c050456b0a46",
	"scavenging_run":       "04da4fe59186325a724478c1b487a780e469d55d6c8e4a0cfc3e4e3a57492447",
	"scavenging_set":       "eb74ff4766923fa3d963b2e08b14d4b63cc0f7f045d44f98fd34183deff37657",
	"service_restart":      "7d279809f65afac3a46f030b6057f5a863fdd134b0600990d8324c10770d2a89",
	"status":               "c83b8fd99544c2f4f3e11df4886d83f2ad82ae228beacd56923f0904fe44df98",
	"zone_allow_nonsecure": "5161f84067295ab2a3e0cc70a62effa27dbb19d66b25fe286bd98e4812841656",
	"zone_create":          "d6d79c23ee1c219cbae0f57ab6d100339d6741084169acef96f20ec1a4424709",
	"zone_get":             "04e95fec9837390ac8a7485214f44c60407a3a1765c1d8acb54532cb54f2debe",
	"zone_list":            "af6a76aa600c25ffa8aa48216d70daed6a7ce7c7fde37e067ff32264da48fc70",
	"zone_reload":          "76f3ccb3ac312ca272953d244b5b6156fa4c5d448ba9e9aa2e5322b936dabdaa",
	"zone_remove":          "4f7cd59c041b0e06d0eb032ea84b84cd70f0e86da8db4e2ae4c929b88443a6e0",
	"zone_set_scope":       "bca583c3d69e957785675dffa36736d4afb45e523d200dc4a971a2ac00318b20",
	"zone_set_transfer":    "75c045ecdb93e3899565c1ccff1cd49c0543b0e619771a318b57ded12acd96d2",
	"zone_set_update":      "60a6521cbad3e02b798f2c10cfb367de5353706f2ee8422db4b6a45c387d795b",
}
