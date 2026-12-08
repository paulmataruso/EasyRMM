package office

// GVLKs are the Generic Volume License Keys of the volume (LTSC) products,
// from Microsoft Learn, "GVLKs for KMS and Active Directory-based activation
// of Office, Project, and Visio":
// https://learn.microsoft.com/en-us/office/volume-license-activation/gvlks
//
// A KMS install names the key in the Product element (PIDKEY), as Learn's
// "Deploy Office LTSC 2024" says, because the rc.31 proof and a real Office
// Deployment Tool run found no key installed after a Volume install. The
// device script (software/office-activate.ps1, $script:Gvlk) repeats this table, since
// what it writes into configuration.xml may come only from its own allow-lists;
// a test keeps the two equal. Office 2019 has GVLKs on that page too, but the
// support matrix does not offer it (see Families), so its IDs are not here.
var GVLKs = map[string]string{
	"ProPlus2024Volume":    "XJ2XN-FW8RK-P4HMP-DKDBV-GCVGB",
	"Standard2024Volume":   "V28N4-JG22K-W66P8-VTMGK-H6HGR",
	"VisioPro2024Volume":   "B7TN8-FJ8V3-7QYCP-HQPMV-YY89G",
	"VisioStd2024Volume":   "JMMVY-XFNQC-KK4HK-9H7R3-WQQTV",
	"ProjectPro2024Volume": "FQQ23-N4YCY-73HQ3-FM9WC-76HF4",
	"ProjectStd2024Volume": "PD3TT-NTHQQ-VC7CY-MFXK3-G87F8",
	"ProPlus2021Volume":    "FXYTK-NJJ8C-GB6DW-3DYQT-6F7TH",
	"Standard2021Volume":   "KDX7X-BNVR8-TXXGX-4Q7Y8-78VT3",
	"VisioPro2021Volume":   "KNH8D-FGHT4-T8RK3-CTDYJ-K2HT4",
	"VisioStd2021Volume":   "MJVNY-BYWPY-CWV6J-2RKRT-4M8QG",
	"ProjectPro2021Volume": "FTNWT-C6WBT-8HMGF-K9PRX-QV9H8",
	"ProjectStd2021Volume": "J2JDC-NJCYY-9RGQ4-YXWMH-T3D4T",
}
