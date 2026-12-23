package storage

// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed
// script is a changed line.
var pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials
	"vhd_compact":    "819e154e3e492c4e1f266a17213b0aa7bcf257e8c219022cbeb9721ea72beefc",
	"vhd_convert":    "d575d456250e2c3ac715b37040f13fbbb07106673983a4bff99b719618bcb99a",
	"vhd_copy":       "7ea91947ab46b0031be44d08ea90752e9110670ea5c95573a46010625c91bf59",
	"vhd_create":     "c557128072c34c581d55663107d6517b48cd484184c17ddf35946a26b65451f3",
	"vhd_delete":     "8e5621905870798a16c5f9d23b3c83d130332367fb5032d35bc2df6a6eb9d234",
	"vhd_expand":     "76923508165ab57a0b80db57dd5e901c3e84d4a1567ea36e3d024bfa4d10445d",
	"vhd_get":        "e0cf199dfb82e2d26033ddb22bb55303be64bf8976dfe4e2a1f920e518852d5d",
	"vhd_list":       "21afa9908d896db7e072dc04f73461160044ae69fd7b66e7f41c10a25627795c",
	"vhd_merge":      "fcb8d8df5335a987beb8544040454ba0264cd577625a63417b4d0bfa2958a079",
	"vhd_shrink":     "8baebd620a6be98f3ac5e6ae92ecd32a679c10b40c2627ff834275f4aa6e198f",
	"vm_disk_attach": "3f02d6a814be07e79f01fc3438a6c05b9e4810d93c5ffeb92db1d0aab215f4c7",
	"vm_disk_detach": "c2def75484c6c86a9b328be22b9a3203e408353969131f3970094c70ee9f9a97",
	"vm_dvd_set":     "16b5117f960522b50f3a7da2114840b5375d4b6212e22689cd31aff1f804b05b",
}
