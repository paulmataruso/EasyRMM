package checkpoints

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"checkpoint_apply":  "a4da333c0d847271d96c96cc15f37208c87a880ccb8a36128a5f9ee653733c2d",
	"checkpoint_create": "3d649bacf0dad90a95c04f958897dbc5f0a4e4a53acfd40f474302962420fa99",
	"checkpoint_delete": "2c9398d73c8b010cb405b98ed0e8dea7c61ff227ebaabd2620a5a1c28eaf6df3",
	"checkpoint_list":   "1b971f15c54aebbc4b93841850c3a30556bb7312d9fa5cf2692277900594d7ab",
	"checkpoint_rename": "1f4fbd7804bb970c6480f07e492f57232679e989c219dba078c251d06df70ec3",
}
