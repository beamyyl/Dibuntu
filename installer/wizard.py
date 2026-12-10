#!/usr/bin/env python3
"""Dibuntu's GTK wizard for the live session."""
import os
from pathlib import Path
import re
import subprocess
import threading
from zoneinfo import available_timezones

import gi
gi.require_version("Gtk", "4.0")
gi.require_version("GdkPixbuf", "2.0")
from gi.repository import GdkPixbuf, Gio, GLib, Gtk

from storage import Assignment, GIB, Plan, discover, install

MODES = {
    "existing": "Use existing partitions",
    "erase": "Erase disk",
    "free": "Use unallocated space",
    "manual": "Manual partitioning",
}
DESKTOPS = {
    "gnome": "GNOME with GDM",
    "kde": "KDE Plasma with SDDM",
    "xfce": "Xfce with LightDM",
}
KEYBOARDS = {
    "us": "English (US)", "gb": "English (UK)", "de": "German", "fr": "French",
    "es": "Spanish", "ro": "Romanian", "it": "Italian", "pt": "Portuguese",
    "br": "Portuguese (Brazil)", "pl": "Polish", "ua": "Ukrainian", "ru": "Russian",
    "tr": "Turkish", "se": "Swedish", "jp": "Japanese", "ara": "Arabic",
}
STEPS = ("Desktop", "Storage", "Account", "Review", "Progress")


def label(text, style=None):
    item = Gtk.Label(label=text, xalign=0, wrap=True, selectable=False)
    if style:
        item.add_css_class(style)
    return item


def dropdown(values):
    return Gtk.DropDown(model=Gtk.StringList.new(list(values)), enable_search=True)


def entry(text="", password=False):
    if password:
        return Gtk.PasswordEntry(show_peek_icon=True)
    return Gtk.Entry(text=text)


def size(value):
    return f"{value / GIB:.1f} GiB"


def title_for(disk):
    return f"{(disk.node.get('model') or 'Disk').strip()} · {size(disk.node['size'])} · {disk.path}"


class Wizard(Gtk.Application):
    def __init__(self):
        super().__init__(application_id="org.dibuntu.Installer", flags=Gio.ApplicationFlags.NON_UNIQUE)
        self.step = 0
        self.busy = False
        self.plan = None
        self.account = {}
        self.logpath = Path("/run/dibuntu-install.log")

    def do_activate(self):
        self.window = Gtk.ApplicationWindow(application=self, title="Install Dibuntu")
        self.window.set_default_size(850, 700)
        self.window.connect("close-request", lambda *_: self.busy)
        header = Gtk.HeaderBar()
        header.set_title_widget(label("Dibuntu", "title-3"))
        theme = Gtk.ToggleButton(label="Dark mode")
        theme.connect("toggled", self.toggle_theme)
        header.pack_end(theme)
        self.window.set_titlebar(header)

        root = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=14)
        root.set_margin_start(32)
        root.set_margin_end(32)
        root.set_margin_top(18)
        root.set_margin_bottom(20)
        self.window.set_child(root)

        self.step_label = label("")
        self.step_label.add_css_class("dim-label")
        root.append(self.step_label)
        self.stack = Gtk.Stack(transition_type=Gtk.StackTransitionType.CROSSFADE)
        self.stack.set_vexpand(True)
        root.append(self.stack)
        self.pages = [self.new_page(name) for name in STEPS]
        self.desktop_page()
        self.storage_page()
        self.account_page()
        self.review_page()
        self.progress_page()

        self.error = label("", "error")
        self.error.set_visible(False)
        root.append(self.error)
        footer = Gtk.Box(spacing=8)
        logo = Path(os.environ.get("DIBUNTU_VERIFIED_BUNDLE", "/nonexistent")) / "apt/ubuntu-logo.svg"
        if logo.is_file():
            pixbuf = GdkPixbuf.Pixbuf.new_from_file_at_scale(str(logo), -1, 24, True)
            footer.append(Gtk.Image.new_from_pixbuf(pixbuf))
        attribution = label("Based on Ubuntu", "dim-label")
        attribution.set_hexpand(True)
        footer.append(attribution)
        self.back = Gtk.Button(label="Back")
        self.back.connect("clicked", lambda *_: self.show_step(self.step - 1))
        footer.append(self.back)
        self.next = Gtk.Button(label="Continue")
        self.next.add_css_class("suggested-action")
        self.next.connect("clicked", self.advance)
        footer.append(self.next)
        root.append(footer)
        self.show_step(0)
        self.window.present()

    @staticmethod
    def toggle_theme(button):
        Gtk.Settings.get_default().set_property("gtk-application-prefer-dark-theme", button.get_active())

    def new_page(self, name):
        scroll = Gtk.ScrolledWindow(hscrollbar_policy=Gtk.PolicyType.NEVER)
        page = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
        page.set_margin_end(8)
        scroll.set_child(page)
        self.stack.add_named(scroll, name)
        return page

    def desktop_page(self):
        page = self.pages[0]
        page.append(label("Choose your desktop", "title-1"))
        self.desktop = dropdown(DESKTOPS.values())
        page.append(self.desktop)

    def storage_page(self):
        page = self.pages[1]
        page.append(label("Choose where to install Dibuntu", "title-1"))
        self.mode = dropdown(MODES.values())
        self.mode.connect("notify::selected", lambda *_: self.render_storage())
        page.append(self.mode)
        actions = Gtk.Box(spacing=8)
        refresh = Gtk.Button(label="Refresh disks")
        refresh.connect("clicked", lambda *_: self.refresh())
        actions.append(refresh)
        self.gparted = Gtk.Button(label="Open GParted")
        self.gparted.connect("clicked", self.open_gparted)
        actions.append(self.gparted)
        page.append(actions)
        self.inventory = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12)
        page.append(self.inventory)
        self.disks = {}

    def account_page(self):
        page = self.pages[2]
        page.append(label("Set up your account", "title-1"))
        self.keyboard = dropdown(KEYBOARDS.values())
        self.keyboard.connect("notify::selected", self.set_live_keyboard)
        self.zones = sorted(available_timezones() - {"localtime"})
        self.timezone = dropdown(self.zones)
        self.timezone.set_selected(self.zones.index("Etc/UTC"))
        self.hostname = entry("dibuntu")
        self.username = entry()
        self.password = entry(password=True)
        self.repeat = entry(password=True)
        form = Gtk.Grid(column_spacing=16, row_spacing=10)
        fields = (("Keyboard layout", self.keyboard), ("Time zone", self.timezone),
                  ("Computer name", self.hostname), ("Username", self.username),
                  ("Password", self.password), ("Confirm password", self.repeat))
        for index, (caption, widget) in enumerate(fields):
            form.attach(label(caption), 0, index, 1, 1)
            widget.set_hexpand(True)
            form.attach(widget, 1, index, 1, 1)
        page.append(form)

    def review_page(self):
        page = self.pages[3]
        page.append(label("Review your installation", "title-1"))
        self.summary = label("")
        self.summary.set_selectable(True)
        page.append(self.summary)
        self.confirm = Gtk.CheckButton(label="I approve the listed partition changes and formats.")
        page.append(self.confirm)

    def progress_page(self):
        page = self.pages[4]
        self.progress_title = label("Installing Dibuntu", "title-1")
        page.append(self.progress_title)
        self.progress = Gtk.ProgressBar()
        page.append(self.progress)
        self.log = Gtk.TextView(editable=False, monospace=True, wrap_mode=Gtk.WrapMode.CHAR)
        scroll = Gtk.ScrolledWindow(min_content_height=300, vexpand=True)
        scroll.set_child(self.log)
        page.append(scroll)

    def set_live_keyboard(self, *_):
        layout = list(KEYBOARDS)[self.keyboard.get_selected()]
        subprocess.run(["setxkbmap", layout], check=False)

    def show_step(self, step):
        self.step = step
        self.stack.set_visible_child_name(STEPS[step])
        self.step_label.set_text("   /   ".join(
            f"[{name}]" if index == step else name for index, name in enumerate(STEPS)))
        self.error.hide()
        self.back.set_visible(step not in (0, 4))
        self.next.set_label({3: "Install Dibuntu", 4: "Close"}.get(step, "Continue"))
        if step == 1 and not self.disks:
            self.refresh()
        if step == 3:
            account = self.account
            self.summary.set_text(
                f"{DESKTOPS[account['desktop']]}\n{account['username']} on {account['hostname']}\n"
                f"{KEYBOARDS[account['keyboard']]} · {account['timezone']}\n\n{self.plan.review()}")
            self.confirm.set_visible(self.plan.destructive)
            self.confirm.set_active(False)

    def show_error(self, message):
        self.error.set_text(str(message))
        self.error.show()

    def refresh(self):
        self.error.hide()
        try:
            self.disks = discover()
            self.render_storage()
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            self.disks = {}
            self.render_storage()
            self.show_error(error)

    def open_gparted(self, *_):
        try:
            eligible = [disk.path for disk in discover().values() if not disk.blocked]
            if not eligible:
                raise ValueError("There are no available disks for manual partitioning.")
            self.busy = True
            self.window.set_sensitive(False)
            process = subprocess.Popen(["gparted", *eligible])
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            self.busy = False
            self.window.set_sensitive(True)
            self.show_error(error)
            return

        def wait():
            code = process.wait()
            GLib.idle_add(self.gparted_closed, code)

        threading.Thread(target=wait, daemon=True).start()

    def gparted_closed(self, code):
        self.busy = False
        self.window.set_sensitive(True)
        self.refresh()
        if code:
            self.show_error(f"GParted exited with status {code}.")

    def render_storage(self):
        while child := self.inventory.get_first_child():
            self.inventory.remove(child)
        mode = list(MODES)[self.mode.get_selected()]
        self.gparted.set_visible(mode == "manual")
        self.choices = []
        self.rows = []
        if mode == "manual":
            self.inventory.append(label("Apply changes in GParted, then assign partitions here."))
        for disk in self.disks.values():
            self.inventory.append(label(title_for(disk), "heading"))
            if disk.blocked:
                self.inventory.append(label("Unavailable · mounted, active, read-only or live media", "dim-label"))
            for part in disk.parts:
                info = f"{part['path']} · {size(part['size'])} · {part['fstype'] or 'Unformatted'}"
                if part in disk.esps:
                    info += " · EFI System Partition"
                self.inventory.append(label(info))
                if mode in {"existing", "manual"} and not disk.blocked:
                    row = Gtk.Box(spacing=8)
                    role = dropdown(("Unused", "/", "/boot/efi", "/home", "Data mount point", "swap"))
                    format_it = Gtk.CheckButton(label="Format")
                    custom = entry("/data")
                    custom.set_visible(False)
                    role.connect("notify::selected",
                                 lambda widget, _, field=custom: field.set_visible(widget.get_selected() == 4))
                    row.append(role)
                    row.append(custom)
                    row.append(format_it)
                    self.inventory.append(row)
                    self.rows.append((disk, part["path"], role, custom, format_it))
            for extent in disk.free:
                free = f"{size(extent.sectors * disk.sector)} unallocated · sectors {extent.start}–{extent.end}"
                self.inventory.append(label(free, "dim-label"))
                if mode == "free":
                    plan = Plan(mode, (disk,), extent=extent)
                    self.add_choice(plan, f"{disk.path} · {free}")
            if mode == "erase" and not disk.blocked:
                self.add_choice(Plan(mode, (disk,)), title_for(disk))
        if mode in {"erase", "free"}:
            if self.choices:
                self.choice = dropdown([caption for _, caption in self.choices])
                self.inventory.prepend(self.choice)
            else:
                self.inventory.prepend(label("No available locations meet this storage option."))
        elif not self.disks:
            self.inventory.append(label("No disks found."))

    def add_choice(self, plan, caption):
        try:
            plan.validate()
        except ValueError:
            return
        self.choices.append((plan, caption))

    def collect_storage(self):
        mode = list(MODES)[self.mode.get_selected()]
        if mode in {"erase", "free"}:
            if not self.choices:
                raise ValueError("Choose a disk or unallocated extent.")
            return self.choices[self.choice.get_selected()][0]
        disks = {}
        assignments = []
        for disk, path, selector, custom, format_it in self.rows:
            role = (None, "/", "/boot/efi", "/home", custom.get_text().strip(), "swap")[
                selector.get_selected()]
            if role is not None:
                disks[disk.path] = disk
                assignments.append(Assignment(path, role, format_it.get_active()))
        plan = Plan(mode, tuple(disks.values()), tuple(assignments))
        plan.validate()
        return plan

    def collect_account(self):
        username = self.username.get_text().strip()
        hostname = self.hostname.get_text().strip()
        password = self.password.get_text()
        if not re.fullmatch(r"[a-z][a-z0-9_-]{0,31}", username) or username in {
                "root", "nobody", "daemon", "bin", "sys", "sync", "games", "man", "lp", "mail",
                "news", "uucp", "proxy", "www-data", "backup", "list", "irc", "_apt", "gdm", "sddm",
                "lightdm", "messagebus", "polkitd", "syslog", "ubuntu", "gnome-initial-setup", "gdm-greeter"}:
            raise ValueError("Choose a new username using lowercase letters, numbers, underscores or hyphens.")
        if not re.fullmatch(r"[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?", hostname):
            raise ValueError("Use a computer name of up to 63 letters, numbers or hyphens.")
        if not password or password != self.repeat.get_text() or any(c in password for c in "\r\n\0"):
            raise ValueError("Enter matching, nonempty passwords.")
        self.account = {
            "desktop": list(DESKTOPS)[self.desktop.get_selected()],
            "keyboard": list(KEYBOARDS)[self.keyboard.get_selected()],
            "timezone": self.zones[self.timezone.get_selected()],
            "hostname": hostname,
            "username": username,
            "password": password,
        }

    def advance(self, *_):
        self.error.hide()
        try:
            if self.step == 1:
                self.plan = self.collect_storage()
            elif self.step == 2:
                self.collect_account()
            elif self.step == 3:
                if self.plan.destructive and not self.confirm.get_active():
                    raise ValueError("Approve the listed partition changes before installing.")
                self.run_install()
                return
            elif self.step == 4:
                self.window.close()
                return
            self.show_step(self.step + 1)
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            self.show_error(error)

    def run_install(self):
        flags = os.O_CREAT | os.O_WRONLY | os.O_TRUNC | os.O_NOFOLLOW
        os.close(os.open(self.logpath, flags, 0o600))
        self.busy = True
        self.show_step(4)
        self.next.set_sensitive(False)
        account = dict(self.account)
        self.account.pop("password")
        self.password.set_text("")
        self.repeat.set_text("")

        def worker():
            failure = None
            try:
                with self.logpath.open("w") as output:
                    install(self.plan, account, output)
            except subprocess.CalledProcessError as error:
                failure = f"An installation command exited with status {error.returncode}."
            except Exception as error:
                failure = str(error)
            finally:
                account.pop("password")
                GLib.idle_add(self.installed, failure)

        GLib.timeout_add(500, self.update_log)
        threading.Thread(target=worker, daemon=True).start()

    def update_log(self):
        if self.logpath.exists():
            with self.logpath.open("rb") as source:
                source.seek(max(0, self.logpath.stat().st_size - 24000))
                text = source.read().decode(errors="replace")
            buffer = self.log.get_buffer()
            buffer.set_text(text)
            self.log.scroll_to_iter(buffer.get_end_iter(), 0, False, 0, 0)
        if self.busy:
            self.progress.pulse()
        return self.busy

    def installed(self, failure):
        self.busy = False
        self.update_log()
        self.next.set_sensitive(True)
        if failure is not None:
            self.progress_title.set_text("Installation stopped")
            self.show_error(f"{failure}\nLog saved to {self.logpath}")
        else:
            self.progress_title.set_text("Dibuntu is installed")
            self.progress.set_fraction(1)
            self.progress.set_text("Restart and select Dibuntu from the firmware boot menu.")
            self.progress.set_show_text(True)


if __name__ == "__main__":
    raise SystemExit(Wizard().run())
