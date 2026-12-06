package fileshares

// pins are the SHA-256 of each action's assembled script (see Script).
var pins = map[string]string{
	"folder_browse":       "a1d73eeb05a5bb6566a1be39111366c058f7ee7d218bd367923e3d93e42bf9bb",
	"ntfs_ace_remove":     "55fa188ffaf622206b628590e101140c69dff0dfedbf02e29140248daf8d7d04",
	"ntfs_ace_set":        "dd2dd179dbd5f74c9212ffb9ca47164272309ed58a2afe29f81cd4edaf29858d",
	"ntfs_acl_get":        "f031e61effacdec267cd924d1e0ab15e8ed8319e1e3230e72f43f8b3a8f6dbb4",
	"ntfs_preview":        "1962b56fbbba477a47d398bc8c0b3da097ba91982ccb40ae3b0fa25c69ab68f2",
	"openfile_close":      "4e82c30c22874273a124771c414c080eb5646ee8ae8a1ffbf0cca99ec9267997",
	"openfile_list":       "e03994f43d05e3401a890b9d42b2d4625665540e095ed06cea6a9603db80dbc2",
	"quota_list":          "be7ecbc1e4200c9e2247469cd40057ffd03960b98c1f9ebe7aea093a8a6c426a",
	"quota_remove":        "cf9c458be5f33969d69a6067156e53da1b7c278fcf6df77b7b9fdc33e91020d1",
	"quota_set":           "33057d9fa8210bb9e6cea13c7a53255b82e50cb30d18eadba12366b52210286f",
	"quota_template_list": "8c578555e0c16d3f93ae950fad1cc24796622a5fd02ed246de9bf362fdfc56d8",
	"session_close":       "b5f622449a52f9999f5b6a8764dd121084a07485aa3f6a58b0e3d639493d4cab",
	"session_list":        "7fadf2c1895d64b2ce5451e2fc575abda99efaef2d95eb4bd022166d4d7029d8",
	"share_block":         "ebc2101a735917d41432229edc269f0eeb887b701b802f3975f762b3eaacb5a4",
	"share_create":        "6e47e0c96a416909516f7575fb9d11380fea0189499c10b790379dc0e5305de4",
	"share_events":        "62d2b311f79507139d82db32c7fb931116717df47728b1004aa875238ac1ea23",
	"share_grant":         "af0fdc2a0ace255703b94c9438b7ba372899c036b56781c32cb6d1243d2b446b",
	"share_list":          "9a1078f3f23b7e3258e3082765d91360d3f2e6dff335dabd80875d4b0f70bd3b",
	"share_perms_get":     "92023f92bc38be583942ee88ce7777b4daeef64e357bdc1ad227fe4d5c23b63a",
	"share_remove":        "e289238271623fdf068fb1190efafd84b4ae07a1cc494f4a0f40f7f75884f401",
	"share_revoke":        "cf9d1acd9a104a96470b03689cbfc1e08f78058ece695b4c91f800bb549298ab",
	"share_set":           "be184eb22274c47d4bacda1bf1fd7660517b2d1ac2930a7b5959903d724b9a86",
	"share_unblock":       "7d4662b51eb637354544c9cb6d6a61096ecbe30b2f5749a61feb12bc05ef9d4d",
	"status":              "987c055d4ba9b2fb3be26fed3ff99c4f472f4259bd04663a5e663180be59ac5c",
}
