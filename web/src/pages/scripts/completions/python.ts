import { items, snippet, type CompletionItem } from "./types";

const KEYWORDS = items("command", [
  "False|Boolean false", "None|No value", "True|Boolean true", "and|Both are true", "as|Name an import or a handler", "assert|Check a condition", "async|Asynchronous function", "await|Wait for an awaitable", "break|Leave a loop", "class|Define a class", "continue|Next loop pass", "def|Define a function", "del|Delete a name", "elif|Another branch", "else|Fallback branch", "except|Handle an error", "finally|Always run", "for|Loop over items", "from|Import from a module", "global|Use a global name", "if|Branch", "import|Import a module", "in|Is a member of", "is|Is the same object", "lambda|Small anonymous function", "nonlocal|Use an outer name", "not|Negate", "or|Either is true", "pass|Do nothing", "raise|Raise an error", "return|Return a value", "try|Start error handling", "while|Loop while true", "with|Use a context manager", "yield|Produce a value",
]);

const BUILTINS = items("command", [
  "print|Print text", "input|Read a line of input", "len|Length of a sequence", "range|Sequence of numbers", "enumerate|Index and item pairs", "zip|Pair up sequences", "map|Apply a function to items", "filter|Keep matching items", "sorted|Sorted copy", "reversed|Reversed iterator", "sum|Add up numbers", "min|Smallest item", "max|Largest item", "abs|Absolute value", "round|Round a number", "any|True if any item is true", "all|True if all items are true", "open|Open a file", "isinstance|Check a type", "issubclass|Check a subclass", "type|Type of an object", "str|Text", "int|Integer", "float|Floating-point number", "bool|Boolean", "bytes|Immutable bytes", "bytearray|Mutable bytes", "list|List", "dict|Dictionary", "set|Set", "frozenset|Immutable set", "tuple|Tuple", "getattr|Read an attribute", "setattr|Set an attribute", "hasattr|Test for an attribute", "callable|Test if callable", "iter|Make an iterator", "next|Next item of an iterator", "repr|Printable form", "format|Format a value", "hex|Hexadecimal text", "oct|Octal text", "bin|Binary text", "ord|Code point of a character", "chr|Character of a code point", "divmod|Quotient and remainder", "pow|Raise to a power", "id|Object identity", "hash|Hash of an object", "dir|List names", "vars|Attributes as a dict", "globals|Global names", "locals|Local names", "exit|Leave the interpreter", "quit|Leave the interpreter", "help|Show help", "super|Parent class", "property|Property decorator", "staticmethod|Static method decorator", "classmethod|Class method decorator", "object|Base class", "slice|Slice object", "memoryview|Memory view", "compile|Compile source", "eval|Evaluate an expression", "exec|Run source", "Exception|Base error", "ValueError|Bad value", "TypeError|Bad type", "KeyError|Missing key", "IndexError|Bad index", "OSError|Operating system error", "FileNotFoundError|Missing file", "PermissionError|Permission denied", "TimeoutError|Timed out", "RuntimeError|Runtime error", "SystemExit|Exit request", "KeyboardInterrupt|Interrupted",
]);

/** Builds `module` and `module.member` items from `member|detail` pairs. */
function mod(name: string, detail: string, members: readonly string[]): CompletionItem[] {
  return [...items("command", [`${name}|${detail}`]), ...items("command", members.map((m) => `${name}.${m}`))];
}

const MODULES: CompletionItem[] = [
  ...mod("os", "Operating system interfaces", ["getcwd|Current directory", "chdir|Change directory", "listdir|List a directory", "makedirs|Make folders", "mkdir|Make a folder", "remove|Delete a file", "rename|Rename a path", "rmdir|Remove an empty folder", "walk|Walk a tree", "getenv|Read an environment variable", "environ|Environment variables", "putenv|Set an environment variable", "getpid|Process id", "geteuid|Effective user id", "kill|Signal a process", "stat|File details", "chmod|Change permissions", "chown|Change owner", "access|Test access", "cpu_count|Processor count", "name|OS family name", "sep|Path separator", "linesep|Line separator", "devnull|Null device", "path.join|Join paths", "path.exists|Does a path exist", "path.isfile|Is it a file", "path.isdir|Is it a folder", "path.basename|File part of a path", "path.dirname|Folder part of a path", "path.abspath|Absolute path", "path.expanduser|Expand ~", "path.getsize|File size", "path.splitext|Split the extension"]),
  ...mod("sys", "Interpreter details", ["argv|Script arguments", "exit|Leave with a code", "stdin|Standard input", "stdout|Standard output", "stderr|Standard error", "platform|Platform name", "version|Python version", "version_info|Python version tuple", "executable|Python executable", "path|Module search path", "modules|Loaded modules", "maxsize|Largest integer index", "byteorder|Byte order"]),
  ...mod("subprocess", "Run other programs", ["run|Run a command and wait", "Popen|Start a command", "check_output|Run and return output", "check_call|Run and raise on failure", "call|Run and return the code", "getoutput|Run through a shell", "PIPE|Capture a stream", "STDOUT|Merge into stdout", "DEVNULL|Discard a stream", "CalledProcessError|Command failed", "TimeoutExpired|Command timed out", "CompletedProcess|Result of run"]),
  ...mod("json", "JSON encoding", ["loads|Parse JSON text", "load|Parse JSON from a file", "dumps|Make JSON text", "dump|Write JSON to a file", "JSONDecodeError|Invalid JSON"]),
  ...mod("pathlib", "Object paths", ["Path|Path object", "PurePath|Path without file access", "Path.cwd|Current directory", "Path.home|Home folder"]),
  ...mod("platform", "Platform details", ["system|OS name", "node|Computer name", "release|OS release", "version|OS version", "machine|Machine type", "processor|Processor name", "platform|Platform string", "python_version|Python version", "uname|System details"]),
  ...mod("shutil", "File operations", ["copy|Copy a file", "copy2|Copy with metadata", "copyfile|Copy contents", "copytree|Copy a tree", "move|Move a path", "rmtree|Delete a tree", "which|Find a program", "disk_usage|Disk space", "make_archive|Make an archive", "unpack_archive|Extract an archive", "chown|Change owner"]),
  ...mod("socket", "Network sockets", ["socket|Make a socket", "gethostname|Computer name", "gethostbyname|Resolve a name", "getfqdn|Full computer name", "getaddrinfo|Resolve an address", "create_connection|Open a TCP connection", "AF_INET|IPv4", "AF_INET6|IPv6", "SOCK_STREAM|TCP", "SOCK_DGRAM|UDP", "timeout|Timeout error", "gaierror|Name resolution error"]),
  ...mod("re", "Regular expressions", ["compile|Compile a pattern", "search|Find a match", "match|Match at the start", "fullmatch|Match all of it", "findall|All matches", "finditer|Iterate matches", "sub|Replace matches", "split|Split on a pattern", "escape|Escape text", "IGNORECASE|Ignore case", "MULTILINE|Multi-line mode", "DOTALL|Dot matches newlines", "VERBOSE|Verbose pattern"]),
  ...mod("datetime", "Dates and times", ["datetime|Date and time", "datetime.now|Current local time", "datetime.utcnow|Current UTC time", "datetime.fromisoformat|Parse ISO text", "date|Date", "date.today|Today", "time|Time of day", "timedelta|Duration", "timezone|Time zone", "timezone.utc|UTC"]),
  ...mod("logging", "Log messages", ["getLogger|Get a logger", "basicConfig|Set up logging", "debug|Log at debug", "info|Log at info", "warning|Log a warning", "error|Log an error", "critical|Log a critical error", "exception|Log an error with a trace", "StreamHandler|Log to a stream", "FileHandler|Log to a file"]),
  ...mod("time", "Time functions", ["time|Seconds since the epoch", "sleep|Wait", "monotonic|Steady clock", "perf_counter|Precise timer", "strftime|Format a time", "gmtime|UTC time tuple", "localtime|Local time tuple"]),
  ...mod("argparse", "Command-line options", ["ArgumentParser|Make a parser", "Namespace|Parsed values"]),
  ...mod("hashlib", "Hashes", ["sha256|SHA-256", "sha1|SHA-1", "md5|MD5", "sha512|SHA-512", "new|Hash by name", "file_digest|Hash a file"]),
  ...mod("urllib.request", "Fetch URLs", ["urlopen|Open a URL", "Request|Build a request", "urlretrieve|Download to a file"]),
  ...mod("urllib.parse", "Split and build URLs", ["urlparse|Split a URL", "urlencode|Encode a query", "quote|Escape a string", "unquote|Unescape a string", "urljoin|Join URLs"]),
  ...mod("tempfile", "Temporary files", ["mkdtemp|Make a temp folder", "mkstemp|Make a temp file", "TemporaryDirectory|Temp folder context", "NamedTemporaryFile|Temp file", "gettempdir|Temp folder path"]),
  ...mod("glob", "Match file names", ["glob|Matching paths"]),
  ...mod("csv", "CSV files", ["reader|Read rows", "writer|Write rows", "DictReader|Read rows as dicts", "DictWriter|Write dict rows"]),
  ...mod("shlex", "Shell-style splitting", ["split|Split a command line", "quote|Quote for a shell", "join|Join with quoting"]),
  ...mod("getpass", "User details", ["getuser|Current user name"]),
  ...mod("pwd", "Unix user database", ["getpwnam|Look up a user by name", "getpwuid|Look up a user by id"]),
  ...mod("signal", "Signals", ["signal|Set a handler", "SIGTERM|Terminate", "SIGINT|Interrupt", "SIGKILL|Kill"]),
  ...mod("threading", "Threads", ["Thread|Thread", "Lock|Lock", "Event|Event"]),
  ...mod("zipfile", "Zip archives", ["ZipFile|Open a zip"]),
  ...mod("base64", "Base64", ["b64encode|Encode", "b64decode|Decode"]),
  ...mod("traceback", "Error traces", ["print_exc|Print the current error", "format_exc|The current error as text"]),
  ...mod("typing", "Type hints", ["Any|Any type", "Optional|Maybe None", "Union|One of types", "List|List type", "Dict|Dict type"]),
  ...items("command", ["collections|Container types", "collections.defaultdict|Dict with defaults", "collections.Counter|Count items", "itertools|Iterator tools", "functools|Function tools", "functools.partial|Fix some arguments", "contextlib|Context manager tools", "dataclasses|Data classes", "enum|Enumerations", "ipaddress|IP addresses", "uuid|Unique ids", "uuid.uuid4|Random id", "secrets|Secure random values", "random|Random numbers", "struct|Binary data", "textwrap|Wrap text", "string|Text constants", "stat|File mode constants", "ssl|TLS", "http.client|HTTP client", "xml.etree.ElementTree|XML trees", "sqlite3|SQLite database", "configparser|INI files", "ctypes|Call native libraries", "winreg|Windows registry", "importlib|Import tools", "atexit|Run at exit", "fnmatch|Match names", "gzip|Gzip files", "tarfile|Tar archives", "locale|Locale", "errno|Error codes", "select|I/O waiting", "pprint|Pretty print", "inspect|Inspect objects", "copy|Copy objects", "math|Math functions", "statistics|Statistics", "decimal|Decimal numbers"]),
];

/** `sys.argv` carries the run's arguments; EASYRMM_JOB_ID and EASYRMM_RUN_ID are in the environment. */
const VARIABLES = items("variable", [
  "__name__|Module name", "__file__|This script's path", "__doc__|Module docstring", "__main__|Main module name", "__init__|Constructor", "__str__|Text form", "__repr__|Printable form", "__enter__|Enter a context", "__exit__|Leave a context",
  "sys.argv[1:]|The arguments", "sys.argv[1]|First argument", "sys.argv[0]|This script's path", "len(sys.argv)|Argument count",
  "os.environ[\"EASYRMM_JOB_ID\"]|Id of this job", "os.environ[\"EASYRMM_RUN_ID\"]|Id of this run", "os.environ.get(\"EASYRMM_JOB_ID\")|Id of this job", "os.environ.get(\"EASYRMM_RUN_ID\")|Id of this run",
  "os.environ.get(|Read an environment variable",
]);

const SNIPPETS: CompletionItem[] = [
  snippet("shebang", "python shebang line", "#!/usr/bin/env python3"),
  snippet("main", "script entry point", "def main():\n    $0\n\n\nif __name__ == \"__main__\":\n    main()"),
  snippet("ifmain", "run when started as a script", "if __name__ == \"__main__\":\n    $0"),
  snippet("if", "if block", "if $0:\n    "),
  snippet("ifelse", "if / else block", "if $0:\n    \nelse:\n    "),
  snippet("for", "for loop", "for item in $0:\n    "),
  snippet("while", "while loop", "while $0:\n    "),
  snippet("def", "function", "def name($0):\n    "),
  snippet("class", "class", "class Name:\n    def __init__(self$0):\n        "),
  snippet("try", "try / except", "try:\n    $0\nexcept Exception as e:\n    print(e, file=sys.stderr)\n    sys.exit(1)"),
  snippet("tryfinally", "try / finally", "try:\n    $0\nfinally:\n    "),
  snippet("with", "with block", "with $0 as f:\n    "),
  snippet("withopen", "read a file", "with open($0, encoding=\"utf-8\") as f:\n    data = f.read()"),
  snippet("withwrite", "write a file", "with open($0, \"w\", encoding=\"utf-8\") as f:\n    f.write(\"\")"),
  snippet("run", "run a command and print its output", "result = subprocess.run([$0], capture_output=True, text=True, check=False)\nprint(result.stdout)"),
  snippet("subrun", "run a command and capture its output", "subprocess.run([$0], capture_output=True, text=True, check=True)"),
  snippet("jsonload", "read a JSON file", "with open($0, encoding=\"utf-8\") as f:\n    data = json.load(f)"),
  snippet("args", "loop over the arguments", "for arg in sys.argv[1:]:\n    $0"),
  snippet("env", "read an environment variable", "os.environ.get(\"$0\", \"\")"),
  snippet("exit", "exit with a code", "sys.exit($0)"),
  snippet("imports", "common imports", "import json\nimport os\nimport subprocess\nimport sys"),
  snippet("logging", "set up logging", "logging.basicConfig(level=logging.INFO, format=\"%(asctime)s %(levelname)s %(message)s\")\nlog = logging.getLogger(__name__)"),
];

export const PYTHON_COMPLETIONS: CompletionItem[] = [...KEYWORDS, ...BUILTINS, ...MODULES, ...VARIABLES, ...SNIPPETS];
