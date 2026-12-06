package policy

// pins are the SHA-256 of each embedded script and of the runner file, written by gen.sh (firewall/gen.sh) and
// reviewed with them: a changed script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"change_keep":     "4af83223e5e7be0705d0a190ce5bcbb5339c18321634ad728dc7bfa1ca2b5169",
	"change_revert":   "f022dce8c1ec1c113da76378c244140aa7b4bb009280921908ee300ba584f6eb",
	"policy_apply":    "c82b7660ed3dac2233b6f304dc4692c79bf47b74021ad969091dd1ca456d847a",
	"policy_ports":    "8d48df63644dd63dcd7616420537ba9245bea04668ac37389a6a540f9aa12503",
	"policy_preview":  "590ef6e12365f4253b495072c8a8513adaf779327e38d58b001312711f890052",
	"policy_status":   "b1976fc4feeefc4ec1615ffc255b7143b6a9acec673c317d665298d44f143a04",
	"policy_undo":     "317f9d566726a7fd18a59c8aa2dd31bc3cb5ec4356d9cbbb326c71f6fda95c1c",
	"firewall-revert": "9229b5f914400287596f27e98c4667627be18f49859488b802d8140a2dca8eb4",
}
