package fileshares

// pins are the SHA-256 of each action's assembled script (see Script).
var pins = map[string]string{
	"folder_browse":       "8faa0a8090bf6503c58ebb170a9323703dabf35a5b049f24f59bd907a56231ac",
	"ntfs_ace_remove":     "6d9c3dc6a205c57ab3cf414730531013d5e8d3a773909524a86684ae60fb3d4a",
	"ntfs_ace_set":        "40dd271bc443f78ec54eaddf0bcdae56da8916c21b48e878cfff433d42d1ac01",
	"ntfs_acl_get":        "0a40436382b1e552a4d443df896f69fce8257748039e644837fb96047b886921",
	"ntfs_preview":        "08ae522c3bedffba1cdb4984cfd9df5159634f6c6cb6e002d71d78a3f2b26b8d",
	"openfile_close":      "91b31aac6ff3c10eae544a96aeac50779d5e9a3f4d3cd6ae41d035b2f71d2a80",
	"openfile_list":       "8f5d832eaacc207e8706d923ce6b1314709a51c11d45a1d96d1c404f483da0d7",
	"quota_list":          "b89446d05ebe1fb27177f1f6b32803dc5abfc266a0c5ea633afeb10d9ae99bee",
	"quota_remove":        "4152102387b80de83e2ff7caa5699addba1a0d4c61181e823b5e1cca2b541aa6",
	"quota_set":           "cb9e913ca1457c496e0625995366e13e75eea30b450b4c1ef224127c59afc117",
	"quota_template_list": "a758a1728233326d8137fdc317db25a048c4ed8edbf61633419b75cdd9a99efc",
	"session_close":       "2c4880b2bb101072270344792c7f09e89337f1a9acbd853ae3c85e668e7a9330",
	"session_list":        "82a7636a183391dec280327cafb204eebcab92e4f7638c4a95bd452329a196de",
	"share_block":         "bac732411a77f8a821af0a8afd299252fea1b36e85dae0f1616f0e0b1987cbc2",
	"share_create":        "815bec92563882eb4cc365b4079fe523ec5f6be39b3a1c061ea2aefa5aaaf3b3",
	"share_events":        "bb043a623744b735b4c0b9919f46f9847c3d76f5ff4e535294ee444db4595ead",
	"share_grant":         "aba08ef668bbd1a9836ebf8d5beb48bc2594096f1f86d44185c5eb1a204eab4e",
	"share_list":          "0b3235b9828a94442832f896507d0966d834b62f9cd43dac83c184c9466d211f",
	"share_perms_get":     "593b47a30a0d010a1f08f89de2041bc315a9ce9b7c92d14c4a86b8a9fd70ef92",
	"share_remove":        "adfde3f043bfb458704d3722a75401a387ee6febbd9040b73978d88d252dc8e8",
	"share_revoke":        "0c60245c0d455a3ccfbb5467098de97c991f4df01ade3ba47e29d21ec6a883df",
	"share_set":           "a894b62d3fdd3ac1f71e8a7b3df8473eff0e9ca7c154021dd577bb8884f023fb",
	"share_unblock":       "4287dd31f84c67ff85b7c85d3c591fb91836c3e6dccceccfa159660ae43885de",
	"status":              "b5aa099bff60ba843dc84f97abd05d7c1b39ecbc86f1a2514f92185a01bfbbef",
}
