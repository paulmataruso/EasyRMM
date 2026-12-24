"""What EasyRMM's deployment sets in Authentik, kept up to date while it runs.

The authentik-setup service of deploy/docker-compose.yml runs this with
Authentik's own command and keeps it running:

    ak shell -c "exec(open('/easyrmm/bin/setup.py').read())"

It waits until the worker has applied EasyRMM's blueprint, then, at the start,
on any change of the console's names and every five minutes (ADR-0061):

* reads the console's names from the files the server writes in /easyrmm/names
  (`primary`, and `old` from the first step of a move to a new name until the
  last), and checks each: a regular file, never a link, at most 512 bytes,
  holding https://host or https://host:port and nothing else. A file that
  fails is not used. Authentik's containers hold secrets, so nothing is read
  from a path the server can write except through this check;
* compares what the blueprint makes of those names and of .env's client secret
  with what Authentik holds, and applies the blueprint again only if they
  differ, with the names as its instance's context. The worker applies a
  blueprint only when the file's bytes change, and the names are not part of
  the file. Applying takes a minute or more, in one transaction that can hold
  up sign-ins, so it is not done when nothing changed. After applying, it
  fails unless Authentik then matches. It also fails if the blueprint reads
  anything else from outside its file, which the comparison would miss;
* sets the system settings blueprints cannot: people may not change their
  email address or username (EasyRMM's administrator set them), and avatars
  are initials, so no browser asks Gravatar for anyone's picture;
* creates the invitation setup.sh decided, if one is pending: its id (the
  link setup.sh printed), the administrator's email, fixed, and when it
  expires. It is single-use, for EasyRMM's enrollment flow only, and
  replaces any earlier invitation of setup.sh's that is still unused. The
  pending file is removed once the invitation exists, so a used one, which
  Authentik deletes, never comes back. (Authentik uses an invitation up when
  its link is opened; an unfinished sign-up goes on in the same browser.)

Once the start has succeeded, a blueprint the worker has marked as failed
does not stop a round: the objects of the earlier apply are still there, so
the names are compared and a pending invitation is made as always, and the
round counts as not succeeded. The worker can leave that mark behind a good
apply: of two applies of the blueprint running at once, the one that fails
saves its own result over the other's. Waiting for the mark to clear would
leave setup.sh's new invitation link refused until a later round.

Each round that succeeds touches /tmp/alive, which the service's health check
reads: a stuck or failing loop turns unhealthy.
"""

import hmac
import os
import stat
import sys
import time
from datetime import UTC, datetime
from urllib.parse import urlsplit
from uuid import UUID

import yaml
from django.db import close_old_connections
from django.db.models.signals import post_save, pre_delete
from django.utils.timezone import now

from authentik.blueprints.models import BlueprintInstance, BlueprintInstanceStatus
from authentik.blueprints.v1.common import BlueprintLoader, Env, File, YAMLTag
from authentik.blueprints.v1.importer import Importer
from authentik.core.management.commands.shell import Command as Shell
from authentik.core.models import Application, User
from authentik.events.models import Event, EventAction
from authentik.flows.models import Flow
from authentik.providers.oauth2.models import OAuth2Provider
from authentik.stages.invitation.models import Invitation
from authentik.stages.redirect.models import RedirectStage
from authentik.tenants.models import Tenant

BLUEPRINT = "EasyRMM - Sign-in"
# What the blueprint reads from .env (!Env). differences() compares all it
# makes of them; check_inputs() refuses a blueprint that reads anything else.
INPUTS = {"EASYRMM_AUTHENTIK_CLIENT_SECRET"}
# What the blueprint reads from its instance's context: the console's names.
# Where it puts them: the provider's redirect URIs (one per name), the
# enrollment flow's last stage, which goes on to EasyRMM's sign-in through
# this provider (sso.DeploymentProviderID), and the application's launch URL.
# EASYRMM_AUTHENTIK_CLIENT_SECRET is the provider's client secret.
PROVIDER = "EasyRMM"
APPLICATION = "easyrmm"
ENROLLMENT_REDIRECT = "easyrmm-enrollment-redirect"
CALLBACK = "/api/v1/auth/sso/callback"
SIGN_IN = "/api/v1/auth/sso/b2927669-72ce-48a1-a83d-8215013be7ab/start"
FLOW = "easyrmm-enrollment"
PENDING = "/easyrmm/invitations/pending"
NAMES = os.environ.get("EASYRMM_NAMES_DIR", "/easyrmm/names")
ALIVE = "/tmp/alive"
NAME_PREFIX = "easyrmm-administrator-"
WAIT_SECONDS = 900
EVERY_SECONDS = 300
POLL_SECONDS = 2


class Failed(Exception):
    """A round that applied nothing right: at the start the service stops, so
    that the deployment's start fails; later it logs and goes on."""


def log(message):
    print(f"authentik-setup: {message}", flush=True)


def wait_for_blueprint(started):
    """The blueprint's instance, once the worker has applied it. After the
    start (started), also one the worker has marked as failed."""
    deadline = time.monotonic() + WAIT_SECONDS
    while True:
        instance = BlueprintInstance.objects.filter(name=BLUEPRINT).first()
        failed = instance is not None and instance.status == BlueprintInstanceStatus.ERROR
        if failed:
            log(f"the blueprint {BLUEPRINT!r} failed to apply; see the authentik-worker log")
        if instance is not None and (
            instance.status == BlueprintInstanceStatus.SUCCESSFUL or (failed and started)
        ):
            if Flow.objects.filter(slug=FLOW).exists():
                return instance
        if failed:
            sys.exit(1)
        if time.monotonic() > deadline:
            log(f"the blueprint {BLUEPRINT!r} was not applied within {WAIT_SECONDS} seconds")
            sys.exit(1)
        time.sleep(3)


def check_inputs(content):
    """Fails if the blueprint reads from outside its file anything but INPUTS:
    another variable (!Env) or a file (!File), which differences() would not
    compare, so a change to it would never reach Authentik."""
    unchecked = set()

    def walk(node):
        if isinstance(node, dict):
            children = [*node.keys(), *node.values()]
        elif isinstance(node, list | tuple):
            children = node
        elif isinstance(node, YAMLTag):
            if isinstance(node, Env) and node.key not in INPUTS:
                unchecked.add(f"!Env {node.key}")
            if isinstance(node, File):
                unchecked.add(f"!File {node.path}")
            children = vars(node).values()
        else:
            return
        for child in children:
            walk(child)

    walk(yaml.load(content, BlueprintLoader))
    if unchecked:
        log(f"the blueprint {BLUEPRINT!r} reads {', '.join(sorted(unchecked))}, which this does not check")
        sys.exit(1)


def valid_origin(text):
    """text as an origin https://host or https://host:port with nothing else,
    lower case, or None."""
    text = text.strip()
    if not text or len(text) > 255 or any(c.isspace() or ord(c) < 32 for c in text):
        return None
    try:
        parts = urlsplit(text)
        port = parts.port
    except ValueError:
        return None
    if parts.scheme != "https" or not parts.hostname or parts.username is not None or parts.password is not None:
        return None
    if parts.path or parts.query or parts.fragment or text.endswith(("?", "#")) or "@" in text:
        return None
    host = parts.hostname
    host = f"[{host}]" if ":" in host else host
    return f"https://{host}" + (f":{port}" if port else "")


def read_name(name):
    """One of the server's names files, or None when it is missing or fails
    the check (the failure is logged, once per change)."""
    path = os.path.join(NAMES, name)
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    except FileNotFoundError:
        return None
    except OSError as exc:
        return reject(name, f"it cannot be opened without following a link ({exc.strerror})")
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            return reject(name, "it is not a regular file")
        if info.st_size > 512:
            return reject(name, "it is longer than 512 bytes")
        text = os.read(fd, 513).decode("utf-8", "replace")
    finally:
        os.close(fd)
    origin = valid_origin(text)
    if origin is None:
        return reject(name, "it is not https://host or https://host:port")
    return origin


_rejected = {}


def reject(name, why):
    if _rejected.get(name) != why:
        _rejected[name] = why
        log(f"the file {os.path.join(NAMES, name)} is not used: {why}")
    return None


def wanted_context():
    """The context the console's names make, or None while the server has
    written no primary name."""
    primary = read_name("primary")
    if primary is None:
        return None
    context = {"public_url": primary}
    old = read_name("old")
    if old is not None and old != primary:
        context["old_url"] = old
    return context


def normalised(uris):
    return sorted(
        (
            str(getattr(uri.matching_mode, "value", uri.matching_mode)),
            uri.url,
            str(getattr(uri.redirect_uri_type, "value", uri.redirect_uri_type)),
        )
        for uri in uris
    )


def differences(context):
    """What Authentik holds that differs from what the blueprint makes of the
    names and .env as they are now, one line each. The client secret is
    compared here only, and never printed."""
    public_url = context["public_url"]
    secret = os.environ["EASYRMM_AUTHENTIK_CLIENT_SECRET"]
    provider = OAuth2Provider.objects.filter(name=PROVIDER).first()
    redirect = RedirectStage.objects.filter(name=ENROLLMENT_REDIRECT).first()
    application = Application.objects.filter(slug=APPLICATION).first()
    missing = [
        f"{what} is missing"
        for what, held in [
            (f"the provider {PROVIDER!r}", provider),
            (f"the stage {ENROLLMENT_REDIRECT!r}", redirect),
            (f"the application {APPLICATION!r}", application),
        ]
        if held is None
    ]
    if missing:
        return missing
    names = [context[k] for k in ("old_url", "public_url") if k in context]
    want_uris = normalised_wanted(names)
    held_uris = normalised(provider.redirect_uris)
    wrong = []
    if held_uris != want_uris:
        wrong.append(
            f"the provider's redirect URIs are {', '.join(u for _, u, _ in held_uris)!r}, "
            f"not {', '.join(u for _, u, _ in want_uris)!r}"
        )
    checks = [
        ("the enrollment flow's redirect", redirect.target_static, public_url + SIGN_IN),
        ("the application's launch URL", application.meta_launch_url, public_url),
    ]
    wrong += [f"{what} is {held!r}, not {want!r}" for what, held, want in checks if held != want]
    if not hmac.compare_digest(provider.client_secret.encode(), secret.encode()):
        wrong.append("the provider's client secret is not EASYRMM_AUTHENTIK_CLIENT_SECRET")
    return wrong


def normalised_wanted(names):
    return sorted(("strict", name + CALLBACK, "authorization") for name in names)


def apply_blueprint(instance, content):
    """Applies the blueprint as the worker does: the file and the instance's
    context, in one transaction, and records when, as the worker does. Raises
    Failed if it does not apply.

    Like the worker's, it records no event per object saved, which ak shell
    otherwise does: about 60 each time.
    """
    post_save.disconnect(Shell.post_save_handler)
    pre_delete.disconnect(Shell.pre_delete_handler)
    try:
        importer = Importer.from_string(content, instance.context)
        valid, _ = importer.validate()
        applied = valid and importer.apply()
    finally:
        post_save.connect(Shell.post_save_handler)
        pre_delete.connect(Shell.pre_delete_handler)
    if not applied:
        raise Failed(f"the blueprint {BLUEPRINT!r} failed to apply; see the lines above")
    BlueprintInstance.objects.filter(pk=instance.pk).update(last_applied=now())
    return True


def follow_names(instance):
    """Applies the blueprint again if Authentik differs from the console's
    names and .env, then fails unless it matches. True when Authentik matches,
    False while the server has written no primary name."""
    content = instance.retrieve()
    check_inputs(content)
    context = wanted_context()
    if context is None:
        return False
    # update(), not save(): no signal starts the worker's own apply.
    BlueprintInstance.objects.filter(pk=instance.pk).update(context=context)
    instance.context = context
    wrong = differences(context)
    if not wrong:
        log("Authentik matches the console's names and .env; nothing applied")
        return True
    for line in wrong:
        log(line)
    log(f"applying the blueprint {BLUEPRINT!r} again, with the names as they are now")
    apply_blueprint(instance, content)
    wrong = differences(context)
    for line in wrong:
        log(line)
    if wrong:
        raise Failed("Authentik does not match the console's names after applying")
    log(f"applied: EasyRMM's provider, enrollment flow and application are at {context['public_url']}"
        + (f", and the old name {context['old_url']} is still accepted" if "old_url" in context else ""))
    return True


def settings():
    tenant = Tenant.objects.get(schema_name="public")
    tenant.default_user_change_email = False
    tenant.default_user_change_username = False
    tenant.avatars = "initials"
    tenant.save()


def read_pending():
    with open(PENDING, encoding="utf-8") as f:
        values = dict(line.split("=", 1) for line in f.read().splitlines() if "=" in line)
    return (
        UUID(values["id"].strip()),
        values["email"].strip().lower(),
        datetime.fromtimestamp(int(values["expires"].strip()), tz=UTC),
    )


def invitation():
    if not os.path.exists(PENDING):
        return
    invite_id, email, expires = read_pending()
    used = Event.objects.filter(
        action=EventAction.INVITE_USED, context__invitation_uuid=invite_id.hex
    ).exists()
    if used:
        log("the pending invitation was already used; run setup.sh --new-invitation for another")
    elif not Invitation.objects.filter(pk=invite_id).exists():
        Invitation.objects.filter(name__startswith=NAME_PREFIX).exclude(pk=invite_id).delete()
        Invitation.objects.create(
            invite_uuid=invite_id,
            name=NAME_PREFIX + invite_id.hex[:8],
            flow=Flow.objects.get(slug=FLOW),
            single_use=True,
            expires=expires,
            fixed_data={"email": email, "username": email},
            created_by=User.objects.get(username="akadmin"),
        )
        log(f"invitation for {email} created; it expires {expires:%Y-%m-%d %H:%M} UTC")
    os.remove(PENDING)
    if expires <= datetime.now(tz=UTC):
        log("that invitation has expired already; run setup.sh --new-invitation for another")


def stamp():
    """What the names files and the pending invitation look like now: a change
    in it starts a round without waiting for the next one."""
    out = []
    for path in (os.path.join(NAMES, "primary"), os.path.join(NAMES, "old"), PENDING):
        try:
            info = os.lstat(path)
            out.append((info.st_mtime_ns, info.st_size, info.st_ino))
        except OSError:
            out.append(None)
    return out


def tick():
    with open(ALIVE, "w", encoding="utf-8") as f:
        f.write(str(int(time.time())))


def round_(started):
    """One round: True when Authentik matches the names, the worker has not
    marked the blueprint as failed, and the settings and any pending
    invitation are done."""
    close_old_connections()
    instance = wait_for_blueprint(started)
    matches = follow_names(instance)
    settings()
    invitation()
    return matches and instance.status != BlueprintInstanceStatus.ERROR


def main():
    first = True
    healthy = False
    announced = 0.0
    last_round = 0.0
    seen = None
    while True:
        current = stamp()
        if first or time.monotonic() - last_round >= EVERY_SECONDS or current != seen:
            seen = current
            last_round = time.monotonic()
            try:
                healthy = round_(started=not first)
            except SystemExit:
                if first:
                    raise
                healthy = False
            except Exception as exc:  # noqa: BLE001 - keep running; the health check shows it
                log(f"a round failed: {type(exc).__name__}: {exc}")
                if first and isinstance(exc, Failed):
                    sys.exit(1)
                healthy = False
            if healthy and first:
                log("done")
                first = False
            elif not healthy and time.monotonic() - announced >= 60:
                announced = time.monotonic()
                log("waiting for the server to write the console's names, or for Authentik to match them")
        if healthy:
            tick()
        time.sleep(POLL_SECONDS)


main()
