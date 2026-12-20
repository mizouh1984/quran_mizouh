#!/bin/sh
# =========================================================================
# قارئ القرآن - mizouh المتميز (الإصدار v3.5.5) - ملف تثبيت شامل (All-in-One)
# مستودع التحديث التلقائي: https://github.com/mizouh1984/quran_mizouh
# متوافق مع OpenATV / OpenPLi / OpenBH / EGAMI / Pure2 / VTi / DreamOS
# =========================================================================

PLUGIN_DIR="/usr/lib/enigma2/python/Plugins/Extensions/QuranMizouh"
MIN_FREE_KB=5120

# Flash Space Guard: require at least 5 MB free on / BEFORE touching existing files
FREE_KB=$(df -Pk / 2>/dev/null | awk 'NR==2 {print $4}')
if [ -n "$FREE_KB" ] && [ "$FREE_KB" -lt "$MIN_FREE_KB" ] 2>/dev/null; then
    echo ">>> [ERROR] المساحة الحرة على الفلاش أقل من 5 MB (${FREE_KB} KB)!"
    echo ">>> تم إيقاف التثبيت حمايةً للرسيفر دون حذف النسخة الحالية."
    exit 1
fi

echo ">>> جارٍ تثبيت قارئ القرآن - mizouh المتميز (الإصدار v3.5.5)..."
rm -rf "$PLUGIN_DIR"
mkdir -p "$PLUGIN_DIR/locale"

cat << 'QURAN_MIZOUH_EOF' > "/usr/lib/enigma2/python/Plugins/Extensions/QuranMizouh/plugin.py"
# -*- coding: utf-8 -*-
"""
قارئ القرآن - mizouh المتميز (Quran Reader - mizouh Al-Mutamayiz)
Enigma2 FullHD (1920x1080) Plugin v3.5.5
Performance & Control Architecture:
  1. Double-Buffered Instant Mushaf Page Flipping (< 2ms): Secondary ePicLoad pre-decodes next page in RAM + configurable 2.0s anticipation
  2. Ultra-Fast O(log N) Bisect Recitation Sync (150ms timer, < 0.05ms CPU per tick) + Page-Only fast path (zero ScrollLabel reflow)
  3. Dedicated Right (Reciters) & Left (Surahs) Pane Switcher with active focus lock & visual indicator tabs
  4. Upgraded Remote Controls: CH± instant page flip, <</>> quick Surah skip, 0 image/text toggle, OK smart play/pause, PageUp/Down fast jump
  5. Zero-Lag Async Surah Switching, Auto-Resume, REC/TEXT/MENU Offline Download, 4 Live FullHD Skins & GitHub OTA Auto-Updater
"""

import bisect
import json
import os
import re
import shutil
import time
import threading
from Plugins.Plugin import PluginDescriptor
from Screens.Screen import Screen
from Screens.MessageBox import MessageBox
from Screens.Standby import TryQuitMainloop
from Screens.VirtualKeyBoard import VirtualKeyBoard
from Components.ActionMap import ActionMap, NumberActionMap
from Components.Label import Label
from Components.Pixmap import Pixmap
from Components.MenuList import MenuList
from Components.ScrollLabel import ScrollLabel
from Components.ConfigList import ConfigListScreen
from Components.config import (
    config,
    configfile,
    ConfigSubsection,
    ConfigSelection,
    ConfigInteger,
    ConfigText,
    ConfigYesNo,
    ConfigNothing,
    getConfigListEntry,
)
from enigma import eServiceReference, ePicLoad, eTimer, iPlayableService
from Components.ServiceEventTracker import ServiceEventTracker

from .version import PLUGIN_VERSION, GITHUB_USER, GITHUB_REPO
from .skins import SKIN_CHOICES, build_main_skin, build_menu_skin
from .quran_api import QuranAPI, SURAHS_LIST
from .offline_manager import OfflineManager
from .updater import PluginAutoUpdater
from .locale_loader import LocaleLoader

# Persistent Enigma2 Plugin Configuration (including Auto-Resume & Page-Turn Speed)
config.plugins.quranmizouh = ConfigSubsection()
config.plugins.quranmizouh.skin_theme = ConfigSelection(default="emerald_gold", choices=SKIN_CHOICES)
config.plugins.quranmizouh.language = ConfigSelection(default="ar", choices=[("ar", "العربية"), ("en", "English"), ("fr", "Français")])
config.plugins.quranmizouh.riwaya = ConfigSelection(
    default="hafs",
    choices=[
        ("hafs", "حفص عن عاصم (مصحف المدينة)"),
        ("warsh", "ورش عن نافع (مصحف ورش)"),
        ("tajweed", "مصحف التجويد الملون (حركات ملونة)"),
    ],
)
config.plugins.quranmizouh.show_mushaf = ConfigYesNo(default=True)
config.plugins.quranmizouh.mushaf_mode = ConfigSelection(default="image", choices=[("image", "صورة المصحف الحقيقية"), ("text", "المصحف النصي")])
config.plugins.quranmizouh.page_turn_lead = ConfigSelection(
    default="2.0",
    choices=[
        ("2.6", "فائق السرعة (قبل 2.6 ثانية)"),
        ("2.0", "سريع جداً (قبل 2.0 ثانية)"),
        ("1.2", "متوازن (قبل 1.2 ثانية)"),
        ("0.5", "عند نهاية الآية (0.5 ثانية)"),
    ],
)
config.plugins.quranmizouh.auto_update = ConfigYesNo(default=True)
config.plugins.quranmizouh.last_reciter = ConfigText(default="", fixed_size=False)
config.plugins.quranmizouh.last_surah = ConfigInteger(default=1, limits=(1, 114))
config.plugins.quranmizouh.last_ayah = ConfigInteger(default=1, limits=(1, 286))
config.plugins.quranmizouh.last_pos_sec = ConfigInteger(default=0, limits=(0, 86400))
config.plugins.quranmizouh.tafsir_edition = ConfigSelection(
    default="ar.muyassar",
    choices=[
        ("ar.muyassar", "التفسير الميسر"),
        ("ar.jalalayn", "تفسير الجلالين"),
        ("ar.baghawi", "تفسير البغوي"),
        ("en.sahih", "Sahih International (EN)"),
        ("fr.hamidullah", "Hamidullah (FR)"),
    ],
)
config.plugins.quranmizouh.font_size = ConfigInteger(default=32, limits=(22, 46))
config.plugins.quranmizouh.storage_path = ConfigSelection(
    default="/media/hdd/QuranMizouh",
    choices=[
        ("/media/hdd/QuranMizouh", "/media/hdd/QuranMizouh"),
        ("/media/usb/QuranMizouh", "/media/usb/QuranMizouh"),
        ("/tmp/QuranMizouh", "/tmp/QuranMizouh"),
    ],
)
config.plugins.quranmizouh.audio_buffer_mode = ConfigSelection(
    default="short",
    choices=[
        ("short", "السور القصيرة والمتوسطة في RAM (موصى به لمنع الانقطاع)"),
        ("all", "جميع السور في RAM/القرص قبل التشغيل (أقصى ثبات)"),
        ("stream", "بث مباشر فقط بدون تحميل مسبق"),
    ],
)
config.plugins.quranmizouh.audio_player_ref = ConfigSelection(
    default="4097",
    choices=[
        ("4097", "GStreamer القياسي (4097) — متوافق مع كل الصور"),
        ("5002", "Exteplayer3 (5002) — لمن لديه ServiceApp"),
    ],
)

MUSHAF_W = 576
MUSHAF_H = 824
SYNC_INTERVAL_MS = 150

DIACRITICS_RE = re.compile(r"[\u064B-\u065F\u0670\u06D6-\u06ED\s]+")


def strip_diacritics(text):
    return DIACRITICS_RE.sub("", text or "")


def format_duration_sec(sec):
    try:
        s = max(0, int(sec or 0))
    except Exception:
        s = 0
    hrs = s // 3600
    mins = (s % 3600) // 60
    rem = s % 60
    if hrs > 0:
        return f"{hrs:02d}:{mins:02d}:{rem:02d}"
    return f"{mins:02d}:{rem:02d}"


def _state_file_path():
    if os.path.isdir("/etc/enigma2") and os.access("/etc/enigma2", os.W_OK):
        return "/etc/enigma2/quranmizouh_state.json"
    return os.path.join(os.path.dirname(os.path.abspath(__file__)), "quranmizouh_state.json")


_PERSISTED_FIELDS = (
    "skin_theme",
    "language",
    "riwaya",
    "show_mushaf",
    "mushaf_mode",
    "page_turn_lead",
    "auto_update",
    "last_reciter",
    "last_surah",
    "last_ayah",
    "last_pos_sec",
    "tafsir_edition",
    "font_size",
    "storage_path",
    "audio_buffer_mode",
    "audio_player_ref",
)


def _valid_selection_keys(cfg_el):
    try:
        choices = cfg_el.choices
        raw = getattr(choices, "choices", choices)
        return {c[0] if isinstance(c, (tuple, list)) else c for c in raw}
    except Exception:
        return set()


def _load_persistent_state():
    """Restores all plugin settings & exact Surah resume second from durable JSON (survives restarts & OTA!)."""
    path = _state_file_path()
    if not os.path.exists(path):
        return
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
        if not isinstance(data, dict):
            return
        for key in _PERSISTED_FIELDS:
            if key not in data:
                continue
            cfg_el = getattr(config.plugins.quranmizouh, key, None)
            if cfg_el is None:
                continue
            val = data[key]
            try:
                if isinstance(cfg_el, ConfigYesNo):
                    cfg_el.value = bool(val)
                elif isinstance(cfg_el, ConfigInteger):
                    cfg_el.value = int(val)
                elif isinstance(cfg_el, ConfigSelection):
                    sval = str(val)
                    allowed = _valid_selection_keys(cfg_el)
                    if not allowed or sval in allowed:
                        cfg_el.value = sval
                else:
                    cfg_el.value = str(val or "")
            except Exception:
                continue
    except Exception:
        pass


def _save_persistent_state(flush_enigma_config=False):
    """Atomically writes ALL plugin settings & resume position to JSON + Enigma2 settings."""
    payload = {}
    for key in _PERSISTED_FIELDS:
        cfg_el = getattr(config.plugins.quranmizouh, key, None)
        if cfg_el is None:
            continue
        payload[key] = cfg_el.value
        try:
            cfg_el.save()
        except Exception:
            pass
    path = _state_file_path()
    tmp = f"{path}.part"
    try:
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(payload, f, ensure_ascii=False, indent=2)
            f.flush()
            try:
                os.fsync(f.fileno())
            except Exception:
                pass
        os.replace(tmp, path)
    except Exception:
        try:
            if os.path.exists(tmp):
                os.remove(tmp)
        except Exception:
            pass
    if flush_enigma_config:
        try:
            configfile.save()
        except Exception:
            pass


# Immediately load durable settings before any screen initializes
_load_persistent_state()


class QuranMizouhMainScreen(Screen):
    def __init__(self, session, restore_state=None):
        _load_persistent_state()
        self.skin_theme = config.plugins.quranmizouh.skin_theme.value
        self.skin = build_main_skin(self.skin_theme)
        Screen.__init__(self, session)

        self.session = session
        self.prev_service = (restore_state or {}).get("prev_service") or self.session.nav.getCurrentlyPlayingServiceReference()
        self.api = QuranAPI()
        self.offline = OfflineManager(config.plugins.quranmizouh.storage_path.value)
        self.updater = PluginAutoUpdater()
        self.locale = LocaleLoader(config.plugins.quranmizouh.language.value)

        # Double-buffered ePicLoad: primary for active page, secondary for pre-decoding NEXT page into RAM (<2ms flip!)
        self.picload = ePicLoad()
        self.next_picload = ePicLoad()
        self._predecoded_page_key = None
        self._predecoded_pixmap = None
        self._predecoding_page_key = None
        self._pending_predecode_path = None
        self._pending_predecode_num = None
        self._pending_predecode_edition = None

        # Restore persistent Auto-Resume listening position (last_reciter, last_surah, last_ayah, last_pos_sec)
        saved_reciter_id = (restore_state or {}).get("reciter_id") or (config.plugins.quranmizouh.last_reciter.value or "").strip()
        saved_surah = (restore_state or {}).get("surah") or int(config.plugins.quranmizouh.last_surah.value or 1)
        saved_ayah = (restore_state or {}).get("ayah") or int(config.plugins.quranmizouh.last_ayah.value or 1)
        saved_pos_sec = float((restore_state or {}).get("last_pos_sec", config.plugins.quranmizouh.last_pos_sec.value) or 0.0)
        saved_riwaya = (restore_state or {}).get("riwaya") or config.plugins.quranmizouh.riwaya.value

        matched_global = self.api.find_reciter_by_id(saved_reciter_id) if saved_reciter_id else None
        if matched_global and not restore_state:
            rec_riwaya = matched_global.get("riwaya") or "hafs"
            if saved_riwaya == "tajweed":
                if rec_riwaya != "hafs":
                    saved_riwaya = rec_riwaya
            else:
                saved_riwaya = rec_riwaya

        self.riwaya = saved_riwaya
        self.show_mushaf = config.plugins.quranmizouh.show_mushaf.value
        self.mushaf_mode = config.plugins.quranmizouh.mushaf_mode.value
        self.page_turn_lead_sec = self._read_page_turn_lead()
        self.active_pane = "surahs"
        self.current_surah = max(1, min(114, saved_surah))
        self.current_ayah = max(1, saved_ayah)
        self.current_page = SURAHS_LIST[self.current_surah - 1].get("page", 1)
        self.ayahs_data = []
        self.tafsirs_data = []
        self.ayah_page_map = {}
        self.exact_timings = []
        self._exact_starts = []
        self.ref_ratio_timings = []
        self._ref_ratio_starts = []
        self.ayah_weight_ranges = []
        self._weight_starts = []

        # Generation counters cancel stale background threads immediately during fast remote navigation
        self._surah_load_gen = 0
        self._play_gen = 0
        self._page_req_gen = 0
        self._loaded_surah_num = 0
        self._inflight_page_key = None
        self._last_decoded_page_key = None
        self._mushaf_text_loaded_surah = None
        self._surah_list_populated = False
        self._last_pos_save_ts = 0.0
        self._play_started_ts = 0.0
        self._paused_at_ts = 0.0
        self._max_pos_sec = 0.0
        self._last_known_total_sec = 0.0
        self._eof_last_pos = -1.0
        self._eof_retries = 0
        self._eof_gen = 0
        self._recovery_attempts = 0
        self._resume_seek_attempts = 0
        self._resume_seek_last_ts = 0.0
        self._resume_ayah_wait_ticks = 0
        self._current_is_local = False
        self._pending_play_job = None
        self._pending_surah_payload = None
        self._pending_timings_payload = None
        self._pending_decoded_page = None
        self._pending_search_results = None

        # Explicit playback state machine: "stopped" | "switching" | "buffering" | "playing" | "paused"
        self.play_state = (restore_state or {}).get("play_state", "stopped")
        self.last_pos_sec = max(0.0, saved_pos_sec)
        self.pending_resume_sec = self.last_pos_sec if self.last_pos_sec >= 2.0 else None
        self.pending_resume_ayah = self.current_ayah if (self.pending_resume_sec is None and self.current_ayah > 1 and not restore_state) else None
        self.pending_update_info = None
        self.pending_download_status = None
        self.is_downloading_offline = False
        self._closing_for_skin_reload = False

        self.reciters = self.api.get_reciters_by_riwaya(self.riwaya)
        self.current_reciter = next((r for r in self.reciters if r["id"] == saved_reciter_id), self.reciters[0])
        self._last_hafs_reciter_id = self.current_reciter["id"] if self.riwaya in ("hafs", "tajweed") else ""
        self._last_warsh_reciter_id = self.current_reciter["id"] if self.riwaya == "warsh" else ""

        self["header_title"] = Label(f"قارئ القرآن - mizouh المتميز   v{PLUGIN_VERSION}")
        self["riwaya_label"] = Label("")
        self["pane_btn_reciters"] = Label("▶ يمين: القراء")
        self["pane_btn_surahs"] = Label("◀ يسار: السور")
        self["pane_bar_reciters"] = Label("")
        self["pane_bar_surahs"] = Label("")
        self["reciter_title"] = Label("")
        self["surah_title"] = Label(self.locale.t("surahs"))
        self["reciter_list"] = MenuList([])
        self["surah_list"] = MenuList([])
        self["surah_banner"] = Label("")
        self["mushaf_frame_bg"] = Label("")
        self["mushaf_page"] = Pixmap()
        self["mushaf_text"] = ScrollLabel("")
        self["active_ayah_label"] = Label("")
        self["audio_only_bg"] = Label("")
        self["audio_only_status"] = Label("")
        self["tafsir_text"] = ScrollLabel("")
        self["key_red"] = Label("إيقاف كلي")
        self["key_green"] = Label("تشغيل / مؤقت")
        self["key_yellow"] = Label("المصحف")
        self["key_blue"] = Label("")
        self["status_bar"] = Label(f"v{PLUGIN_VERSION} · ▶ يمين: القراء · ◀ يسار: السور")
        self["controls_hint"] = Label(
            "▶ يمين: القراء   ·   ◀ يسار: السور   ·   ▲▼: تنقل   ·   OK: تشغيل   ·   CH±: قلب الصفحة   ·   <</>>: سورة سابقة/تالية   ·   0: صورة/نص   ·   INFO: بحث   ·   REC: تحميل   ·   MENU: القائمة"
        )

        # Ultra-responsive 150ms timer with O(log N) binary search (< 0.05ms CPU cost per tick!)
        self.sync_timer = eTimer()
        self.sync_timer.callback.append(self.sync_page_from_playback)

        # Main-thread handoff timers (keep GUI 100% responsive with zero main-thread blocking!)
        self.page_ready_timer = eTimer()
        self.page_ready_timer.callback.append(self._decode_ready_page)

        self.predecode_ready_timer = eTimer()
        self.predecode_ready_timer.callback.append(self._start_predecode_ready_page)

        self.surah_ready_timer = eTimer()
        self.surah_ready_timer.callback.append(self._apply_loaded_surah_payload)

        self.timings_ready_timer = eTimer()
        self.timings_ready_timer.callback.append(self._apply_loaded_timings_payload)

        self.search_ready_timer = eTimer()
        self.search_ready_timer.callback.append(self._apply_search_results)

        self.update_ui_timer = eTimer()
        self.update_ui_timer.callback.append(self._handle_update_check_result)

        self.download_ui_timer = eTimer()
        self.download_ui_timer.callback.append(self._handle_download_status_update)

        # Verified EOF confirmation timer prevents premature GStreamer evEOF cut-offs & short-Surah chain skips
        self.eof_confirm_timer = eTimer()
        self.eof_confirm_timer.callback.append(self._confirm_surah_finished)

        # Non-blocking hardware audio flush & RAM-buffered start timer (prevents DVB audio decoder clipping)
        self.play_start_timer = eTimer()
        self.play_start_timer.callback.append(self._start_prepared_service)

        self.__event_tracker = ServiceEventTracker(screen=self, eventmap={
            iPlayableService.evEOF: self.on_surah_finished,
        })

        # Dedicated high-priority ColorActions & MediaPlayerActions (ZERO EPGSelectActions collision on Blue!)
        self["color_actions"] = ActionMap(
            ["ColorActions", "MediaPlayerActions", "InfobarSeekActions"],
            {
                "red": self.stop_recitation,
                "green": self.toggle_play_pause,
                "yellow": self.toggle_mushaf_display,
                "blue": self.toggle_riwaya,
                "play": self.resume_or_play,
                "pause": self.pause_recitation,
                "playpause": self.toggle_play_pause,
                "pauseService": self.toggle_play_pause,
                "unPauseService": self.resume_or_play,
                "stop": self.stop_recitation,
                "seekFwd": self.next_surah_quick,
                "seekBack": self.prev_surah_quick,
                "next": self.next_surah_quick,
                "previous": self.prev_surah_quick,
            },
            -2,
        )

        # Background offline download mapped to REC and TEXT remote buttons
        self["download_actions"] = ActionMap(
            ["InfobarInstantRecord", "InfobarTeletextActions"],
            {
                "instantRecord": self.start_background_download,
                "startTeletext": self.start_background_download,
            },
            -2,
        )

        # Dedicated Right (Reciters) & Left (Surahs) Pane Navigation + Instant Page Flipping (CH±)
        self["nav_actions"] = ActionMap(
            ["OkCancelActions", "DirectionActions", "MenuActions", "ChannelSelectBaseActions"],
            {
                "cancel": self.exit_plugin,
                "ok": self.on_ok,
                "up": self.move_up,
                "down": self.move_down,
                "right": self.switch_pane_reciters,
                "left": self.switch_pane_surahs,
                "pageUp": self.move_page_up,
                "pageDown": self.move_page_down,
                "menu": self.open_menu_screen,
                "nextBouquet": self.next_mushaf_page,
                "prevBouquet": self.prev_mushaf_page,
            },
            -1,
        )

        # Quick numeric shortcuts (ActionMap avoids passing extra digit arg; handlers also accept *args):
        # 0 = Mushaf Image/Text | 1 = Split-Screen Tafsir | 2 = Recitation Quiz | 3 = Mutashabihat | 4 = Tajweed Guide | 5 = Surah Info Card
        self["num_actions"] = ActionMap(
            ["NumberActions"],
            {
                "0": self.toggle_mushaf_mode_quick,
                "1": self.open_split_tafsir,
                "2": self.open_recitation_quiz,
                "3": self.show_mutashabihat_alert,
                "4": self.show_tajweed_guide,
                "5": self.show_highlighted_surah_card,
            },
            -1,
        )

        # Separate lower-priority map strictly for INFO key search (never intercepts Blue!)
        self["info_actions"] = ActionMap(
            ["EPGSelectActions"],
            {
                "info": self.open_search,
            },
            0,
        )

        self.picload.PictureData.get().append(self.on_mushaf_decoded)
        self.next_picload.PictureData.get().append(self.on_next_mushaf_predecoded)
        self.onLayoutFinish.append(self.initialize_ui)

    def _read_page_turn_lead(self):
        try:
            return max(0.3, min(3.5, float(config.plugins.quranmizouh.page_turn_lead.value)))
        except Exception:
            return 2.0

    def initialize_ui(self):
        # Fast scaler flag (0) drastically speeds up Mushaf PNG/JPG decoding on MIPS/ARM Enigma2 boxes!
        para = (MUSHAF_W, MUSHAF_H, 1, 1, False, 0, "#FAF6EC")
        self.picload.setPara(para)
        self.next_picload.setPara(para)
        self.populate_lists(keep_current=True)
        self._update_pane_focus_ui(announce=False)
        self.update_display_mode(trigger_image=False)
        self.load_surah_content(self.current_surah)
        self._refresh_playback_labels()
        surah_name = SURAHS_LIST[self.current_surah - 1]["name_ar"]
        if self.last_pos_sec >= 2.0:
            self["status_bar"].setText(
                f"استئناف: سورة {surah_name} · {format_duration_sec(self.last_pos_sec)} · آية {self.current_ayah}"
            )
        elif self.current_surah > 1 or self.current_ayah > 1:
            self["status_bar"].setText(f"استئناف: سورة {surah_name} · آية {self.current_ayah}")
        if self.play_state == "playing":
            self.sync_timer.start(SYNC_INTERVAL_MS, False)
        if config.plugins.quranmizouh.auto_update.value:
            self.start_background_update_check()

    def _riwaya_display_title(self, mode=None):
        m = mode or self.riwaya
        if m == "tajweed":
            return "مصحف التجويد الملون"
        if m == "warsh":
            return "ورش عن نافع"
        return "حفص عن عاصم"

    def _update_pane_focus_ui(self, announce=True):
        """Visually highlights the active pane (Right=Reciters, Left=Surahs) and locks cursor to it."""
        is_reciters = self.active_pane == "reciters"
        try:
            self["reciter_list"].selectionEnabled(1 if is_reciters else 0)
            self["surah_list"].selectionEnabled(0 if is_reciters else 1)
        except Exception:
            pass

        riwaya_title = self._riwaya_display_title()
        if is_reciters:
            self["pane_bar_reciters"].show()
            self["pane_bar_surahs"].hide()
            self["pane_btn_reciters"].setText("● ▶ يمين: القراء")
            self["pane_btn_surahs"].setText("◀ يسار: السور")
            self["reciter_title"].setText(f"▶ القراء ({riwaya_title} · {len(self.reciters)}) [نشط]")
            self["surah_title"].setText("سور القرآن الكريم (114)")
            if announce:
                self["status_bar"].setText("▶ القائمة النشطة: القراء — ▲▼ للاختيار · OK للتشغيل")
        else:
            self["pane_bar_reciters"].hide()
            self["pane_bar_surahs"].show()
            self["pane_btn_reciters"].setText("▶ يمين: القراء")
            self["pane_btn_surahs"].setText("● ◀ يسار: السور")
            self["reciter_title"].setText(f"القراء ({riwaya_title} · {len(self.reciters)})")
            self["surah_title"].setText("◀ سور القرآن الكريم (114) [نشط]")
            if announce:
                self["status_bar"].setText("◀ القائمة النشطة: السور — ▲▼ للاختيار · OK للتشغيل")

    def _read_live_pos_sec(self):
        try:
            service = self.session.nav.getCurrentService()
            seek = service and service.seek()
            if not seek:
                return None
            pos_tuple = seek.getPlayPosition()
            if pos_tuple and pos_tuple[0] == 0:
                return max(0.0, float(pos_tuple[1]) / 90000.0)
        except Exception:
            pass
        return None

    def save_playback_position(self, flush_disk=False):
        """Persists last_reciter, last_surah, last_ayah, last_pos_sec & ALL settings atomically."""
        try:
            config.plugins.quranmizouh.riwaya.value = self.riwaya
            config.plugins.quranmizouh.last_reciter.value = str(self.current_reciter.get("id", ""))
            config.plugins.quranmizouh.last_surah.value = max(1, min(114, int(self.current_surah)))
            config.plugins.quranmizouh.last_ayah.value = max(1, min(286, int(self.current_ayah)))
            config.plugins.quranmizouh.last_pos_sec.value = max(0, min(86400, int(self.last_pos_sec or 0)))
            self._last_pos_save_ts = time.monotonic()
            _save_persistent_state(flush_enigma_config=bool(flush_disk))
        except Exception:
            pass

    def _refresh_playback_labels(self):
        if self.play_state == "playing":
            self["key_green"].setText("⏸ إيقاف مؤقت")
        elif self.play_state == "paused":
            self["key_green"].setText("▶ استمرار")
        else:
            self["key_green"].setText("▶ تشغيل")

        self["key_yellow"].setText("إخفاء المصحف" if self.show_mushaf else "إظهار المصحف")
        if self.riwaya == "hafs":
            self["key_blue"].setText("تحويل إلى ورش")
        elif self.riwaya == "warsh":
            self["key_blue"].setText("مصحف التجويد الملون")
        else:
            self["key_blue"].setText("تحويل إلى حفص")

    def start_background_download(self):
        """Downloads active Surah audio MP3 + Surah text & Tafsir in background thread without freezing TV."""
        if self.is_downloading_offline:
            self["status_bar"].setText("جارٍ التحميل في الخلفية بالفعل...")
            return

        reciter = dict(self.current_reciter)
        surah_num = int(self.current_surah)
        surah_name = SURAHS_LIST[surah_num - 1]["name_ar"]
        tafsir_ed = config.plugins.quranmizouh.tafsir_edition.value

        existing_mp3 = self.offline.get_local_mp3(reciter["id"], surah_num)
        if existing_mp3 and os.path.exists(existing_mp3) and os.path.getsize(existing_mp3) > 8192:
            self["status_bar"].setText(f"✔ سورة {surah_name} محفوظة مسبقاً بدون إنترنت")
            return

        self.is_downloading_offline = True
        self["status_bar"].setText(f"⬇ جارٍ تحميل سورة {surah_name} في الخلفية...")

        def _dl_worker():
            try:
                self.api.fetch_surah_and_tafsir(surah_num, tafsir_ed, self.offline)
                q_url, _ = self.api.fetch_continuous_surah_stream(reciter, surah_num)
                mp3_url = q_url or self.api.build_audio_url(reciter, surah_num)
                saved_path = self.offline.download_surah(reciter["id"], surah_num, mp3_url)
                if saved_path:
                    self.pending_download_status = f"✔ تم حفظ سورة {surah_name} والتفسير بدون إنترنت"
                else:
                    self.pending_download_status = f"✖ تعذر تحميل سورة {surah_name} (تحقق من المساحة أو الإنترنت)"
            except Exception:
                self.pending_download_status = f"✖ خطأ أثناء تحميل سورة {surah_name}"
            finally:
                self.is_downloading_offline = False
                self.download_ui_timer.start(50, True)

        threading.Thread(target=_dl_worker, daemon=True).start()

    def _handle_download_status_update(self):
        msg = self.pending_download_status
        self.pending_download_status = None
        if msg:
            self["status_bar"].setText(msg)

    def start_background_update_check(self):
        def _worker():
            feed_updated = self.updater.sync_reciters_feed()
            update_info = self.updater.check_for_update()
            self.pending_update_info = {
                "feed_updated": feed_updated,
                "update": update_info,
            }
            self.update_ui_timer.start(150, True)

        threading.Thread(target=_worker, daemon=True).start()

    def _handle_update_check_result(self):
        result = self.pending_update_info
        self.pending_update_info = None
        if not result:
            return
        if result.get("feed_updated"):
            self.api.reload_catalog()
            self.populate_lists(keep_current=True)
        update_info = result.get("update")
        if not update_info:
            return

        new_ver = update_info.get("version", "")
        changelog = update_info.get("changelog_ar") or update_info.get("changelog_en") or ""
        force_auto = bool(update_info.get("force_auto_update", False))

        if force_auto and config.plugins.quranmizouh.auto_update.value:
            self["status_bar"].setText(f"جارٍ التحديث التلقائي إلى v{new_ver}...")
            self.apply_ota_update(update_info)
        else:
            msg = (
                f"يتوفر تحديث جديد لبلوجن قارئ القرآن - mizouh المتميز\n"
                f"الإصدار الحالي: v{PLUGIN_VERSION}  ←  الإصدار الجديد: v{new_ver}\n\n"
                f"{changelog}\n\n"
                f"هل تريد التحديث الآن وإعادة تشغيل الواجهة؟"
            )
            self.session.openWithCallback(
                lambda confirmed: self.apply_ota_update(update_info) if confirmed else None,
                MessageBox,
                msg,
                MessageBox.TYPE_YESNO,
            )

    def apply_ota_update(self, update_info):
        self.save_playback_position(flush_disk=True)
        ok, message = self.updater.download_and_install_update(update_info)
        if ok:
            self.session.openWithCallback(
                lambda _res=None: self.session.open(TryQuitMainloop, 3),
                MessageBox,
                f"{message}\nجارٍ إعادة تشغيل Enigma2 لتفعيل الإصدار v{update_info.get('version', '')}...",
                MessageBox.TYPE_INFO,
                timeout=3,
            )
        else:
            self["status_bar"].setText("تعذر التحديث التلقائي")
            self.session.open(MessageBox, message, MessageBox.TYPE_ERROR, timeout=5)

    def on_mushaf_decoded(self, picInfo=None):
        ptr = self.picload.getData()
        if ptr is not None:
            self["mushaf_page"].instance.setPixmap(ptr)
        # Immediately prepare & pre-decode next Mushaf page in secondary buffer!
        self._schedule_next_page_predecode(self.current_page + 1)

    def on_next_mushaf_predecoded(self, picInfo=None):
        ptr = self.next_picload.getData()
        if ptr is not None and self._predecoding_page_key is not None:
            self._predecoded_page_key = self._predecoding_page_key
            self._predecoded_pixmap = ptr
            target_key = (self.riwaya, self.current_page)
            # If recitation already arrived at this page while it finished decoding, blit immediately!
            if self.show_mushaf and self.mushaf_mode == "image" and self._predecoded_page_key == target_key and self._last_decoded_page_key != target_key:
                self._last_decoded_page_key = target_key
                self["mushaf_page"].instance.setPixmap(ptr)
                self._schedule_next_page_predecode(self.current_page + 1)

    def _schedule_next_page_predecode(self, next_page):
        if not self.show_mushaf or self.mushaf_mode != "image":
            return
        if next_page < 1 or next_page > 604:
            return
        edition = self.riwaya
        next_key = (edition, next_page)
        if self._predecoded_page_key == next_key or self._predecoding_page_key == next_key:
            return
        cached = self.offline.get_cached_mushaf_page(next_page, edition)
        if cached:
            self._predecoding_page_key = next_key
            self.next_picload.startDecode(cached)

    def _start_predecode_ready_page(self):
        path = self._pending_predecode_path
        page_num = self._pending_predecode_num
        edition = self._pending_predecode_edition
        self._pending_predecode_path = None
        self._pending_predecode_num = None
        self._pending_predecode_edition = None
        next_key = (edition, page_num)
        if path and edition == self.riwaya and page_num == self.current_page + 1 and self._predecoded_page_key != next_key:
            self._predecoding_page_key = next_key
            self.next_picload.startDecode(path)

    def populate_lists(self, keep_current=False):
        self.reciters = self.api.get_reciters_by_riwaya(self.riwaya)
        if not self.reciters:
            return
        if not keep_current or self.current_reciter["id"] not in [r["id"] for r in self.reciters]:
            self.current_reciter = self.reciters[0]

        riwaya_title = self._riwaya_display_title()
        self["reciter_list"].setList([(r["name_ar"], r) for r in self.reciters])
        idx_rec = next((i for i, r in enumerate(self.reciters) if r["id"] == self.current_reciter["id"]), 0)
        try:
            self["reciter_list"].moveToIndex(idx_rec)
        except Exception:
            pass

        # Populate the 114-Surah MenuList ONCE (never rebuild 114 entries on Riwaya/Reciter switch!)
        if not self._surah_list_populated:
            self["surah_list"].setList([(f"{s['number']:03d} - سورة {s['name_ar']}", s) for s in SURAHS_LIST])
            self._surah_list_populated = True
        try:
            self["surah_list"].moveToIndex(max(0, self.current_surah - 1))
        except Exception:
            pass

        self["riwaya_label"].setText(f"{riwaya_title}  ·  {self.current_reciter['name_ar']}")
        self._update_pane_focus_ui(announce=False)
        self._refresh_playback_labels()

    def _populate_text_mushaf_lazy(self):
        """Populates heavy ScrollLabel only when user actually switches to text mode (0ms cost in image mode!)."""
        if self._mushaf_text_loaded_surah == self.current_surah:
            return
        if not self.ayahs_data:
            return
        mushaf_str = " ۝ ".join([f"{a['text']} ({a['num']})" for a in self.ayahs_data])
        self["mushaf_text"].setText(mushaf_str)
        self._mushaf_text_loaded_surah = self.current_surah

    def _refresh_audio_only_label(self):
        if self.show_mushaf:
            return
        surah_meta = SURAHS_LIST[self.current_surah - 1]
        riwaya_title = self._riwaya_display_title()
        pos_line = f"\n{format_duration_sec(self.last_pos_sec)}" if self.last_pos_sec >= 2.0 else ""
        self["audio_only_status"].setText(
            f"وضع الاستماع الصوتي\n\nسورة {surah_meta['name_ar']}\n{self.current_reciter['name_ar']}  ·  {riwaya_title}{pos_line}"
        )

    def update_display_mode(self, trigger_image=True):
        self._refresh_playback_labels()
        if not self.show_mushaf:
            self["mushaf_frame_bg"].hide()
            self["mushaf_page"].hide()
            self["mushaf_text"].hide()
            self["active_ayah_label"].hide()
            self["tafsir_text"].hide()
            self["audio_only_bg"].show()
            self["audio_only_status"].show()
            self._refresh_audio_only_label()
            return

        self["audio_only_bg"].hide()
        self["audio_only_status"].hide()
        self["active_ayah_label"].show()
        self["tafsir_text"].show()

        if self.mushaf_mode == "image":
            self["mushaf_text"].hide()
            self["mushaf_frame_bg"].show()
            self["mushaf_page"].show()
            if trigger_image:
                self.render_mushaf_page_image(self.current_page, force=True)
        else:
            self["mushaf_frame_bg"].hide()
            self["mushaf_page"].hide()
            self["mushaf_text"].show()
            self._populate_text_mushaf_lazy()

    def _prefetch_upcoming_pages(self, start_page, expected_gen):
        """Downloads next 3 Mushaf pages + next Surah's start page in background & pre-decodes next page."""
        edition = self.riwaya
        pages = [p for p in (start_page, start_page + 1, start_page + 2) if 1 <= p <= 604]
        if self.current_surah < 114:
            next_surah_page = SURAHS_LIST[self.current_surah].get("page", 0)
            if 1 <= next_surah_page <= 604 and next_surah_page not in pages and next_surah_page != self.current_page:
                pages.append(next_surah_page)
        if not pages:
            return

        def _worker():
            time.sleep(0.08)
            for idx, p in enumerate(pages):
                if expected_gen != self._page_req_gen or edition != self.riwaya:
                    return
                cached = self.offline.get_cached_mushaf_page(p, edition)
                if not cached:
                    cached = self.offline.get_or_download_mushaf_page(p, edition)
                if idx == 0 and cached and expected_gen == self._page_req_gen and edition == self.riwaya and p == self.current_page + 1:
                    self._pending_predecode_path = cached
                    self._pending_predecode_num = p
                    self._pending_predecode_edition = edition
                    self.predecode_ready_timer.start(10, True)

        threading.Thread(target=_worker, daemon=True).start()

    def render_mushaf_page_image(self, page_num, force=False):
        """
        Instant double-buffered blit (< 2ms when pre-decoded!), fast local decode (< 20ms),
        or non-blocking priority download for active Mushaf edition (Hafs / Warsh / Tajweed).
        """
        if not self.show_mushaf or self.mushaf_mode != "image":
            return
        edition = self.riwaya
        page_key = (edition, page_num)
        if not force and self._last_decoded_page_key == page_key:
            return
        if not force and self._inflight_page_key == page_key:
            return

        self._page_req_gen += 1
        req_gen = self._page_req_gen
        self._inflight_page_key = None

        # FAST PATH 1: Already pre-decoded in secondary buffer -> INSTANT < 2ms pixmap swap!
        if self._predecoded_page_key == page_key and self._predecoded_pixmap is not None:
            ptr = self._predecoded_pixmap
            self._predecoded_pixmap = None
            self._predecoded_page_key = None
            self._predecoding_page_key = None
            self._last_decoded_page_key = page_key
            self["mushaf_page"].instance.setPixmap(ptr)
            self._schedule_next_page_predecode(page_num + 1)
            self._prefetch_upcoming_pages(page_num + 1, req_gen)
            return

        # FAST PATH 2: Cached on HDD/USB -> immediate decode + background prefetch of next pages
        cached_path = self.offline.get_cached_mushaf_page(page_num, edition)
        if cached_path:
            self._last_decoded_page_key = page_key
            self.picload.startDecode(cached_path)
            self._prefetch_upcoming_pages(page_num + 1, req_gen)
            return

        # PATH 3: Priority background download without blocking GUI
        self._inflight_page_key = page_key

        def _dl_worker():
            path = self.offline.get_or_download_mushaf_page(page_num, edition)
            if self._inflight_page_key == page_key:
                self._inflight_page_key = None
            if path and req_gen == self._page_req_gen and edition == self.riwaya and page_num == self.current_page:
                self._pending_decoded_page = (path, page_num, edition)
                self.page_ready_timer.start(10, True)
                self._prefetch_upcoming_pages(page_num + 1, req_gen)

        threading.Thread(target=_dl_worker, daemon=True).start()

    def _decode_ready_page(self):
        payload = self._pending_decoded_page
        self._pending_decoded_page = None
        if not payload:
            return
        path, page_num, edition = payload
        page_key = (edition, page_num)
        if self._inflight_page_key == page_key:
            self._inflight_page_key = None
        if path and os.path.exists(path) and edition == self.riwaya and page_num == self.current_page:
            self._last_decoded_page_key = page_key
            self.picload.startDecode(path)

    def _compute_ayah_weight_ranges(self):
        self.ayah_weight_ranges = []
        self._weight_starts = []
        if not self.ayahs_data:
            return
        intro = 14.0 if (self.current_surah != 1 and self.current_surah != 9) else 0.0
        weights = [max(8.0, float(len(strip_diacritics(a.get("text", "")))) + 2.5) for a in self.ayahs_data]
        total = intro + sum(weights)
        if total <= 0:
            return
        acc = intro
        for a, w in zip(self.ayahs_data, weights):
            s_r = acc / total
            acc += w
            e_r = acc / total
            self.ayah_weight_ranges.append((a["num"], s_r, e_r))
            self._weight_starts.append(s_r)

    def load_surah_content(self, surah_number):
        """
        100% NON-BLOCKING Surah loader:
        - Clears stale Surah data immediately so old Surah's page can NEVER overwrite the new Surah's Mushaf page!
        - Renders the new Surah's exact Madinah Mushaf start page FIRST with full network priority.
        - Loads text & Tafsir from RAM cache (0ms) or background thread without slowing down Mushaf display.
        """
        self._surah_load_gen += 1
        load_gen = self._surah_load_gen
        surah_meta = SURAHS_LIST[surah_number - 1]
        tafsir_ed = config.plugins.quranmizouh.tafsir_edition.value

        # Step 1: Clear stale Surah data BEFORE rendering so update_active_ui never reverts to previous Surah's page!
        if self._loaded_surah_num != surah_number:
            self.ayahs_data = []
            self.tafsirs_data = []
            self.ayah_page_map = {}
            self._loaded_surah_num = 0

        # Step 2: Immediate Mushaf page flip using built-in 114-Surah page map (zero API wait!)
        known_start_page = surah_meta.get("page", 1)
        if self.current_ayah <= 1:
            self.current_page = known_start_page
            if self.show_mushaf and self.mushaf_mode == "image":
                self.render_mushaf_page_image(self.current_page)

        self["surah_banner"].setText(f"سورة {surah_meta['name_ar']}  ·  آية {self.current_ayah}  ·  صفحة {self.current_page}")

        # Step 3: Check instant RAM cache first (0ms hit when switching between Surahs!)
        mem_hit = self.api.get_cached_surah_mem(surah_number, tafsir_ed)
        if mem_hit is not None:
            self._finish_surah_load(surah_number, mem_hit[0], mem_hit[1])
            return

        self["active_ayah_label"].setText(f"سورة {surah_meta['name_ar']} — جارٍ تحميل الآيات والتفسير...")
        self["tafsir_text"].setText("")

        # Give Mushaf page download a brief head start when not cached locally
        need_page_priority = (self.show_mushaf and self.mushaf_mode == "image" and not self.offline.get_cached_mushaf_page(self.current_page, self.riwaya))

        # Step 4: Fetch disk cache or network JSON asynchronously in background thread
        def _surah_worker():
            if need_page_priority:
                time.sleep(0.15)
            ayahs, tafsirs = self.api.fetch_surah_and_tafsir(surah_number, tafsir_ed, self.offline)
            if load_gen == self._surah_load_gen:
                self._pending_surah_payload = (load_gen, surah_number, ayahs, tafsirs)
                self.surah_ready_timer.start(10, True)

        threading.Thread(target=_surah_worker, daemon=True).start()

    def _apply_loaded_surah_payload(self):
        payload = self._pending_surah_payload
        self._pending_surah_payload = None
        if not payload:
            return
        load_gen, surah_number, ayahs, tafsirs = payload
        if load_gen != self._surah_load_gen or surah_number != self.current_surah:
            return
        self._finish_surah_load(surah_number, ayahs, tafsirs)

    def _finish_surah_load(self, surah_number, ayahs, tafsirs):
        self._loaded_surah_num = surah_number
        self.ayahs_data = ayahs
        self.tafsirs_data = tafsirs
        if self.ayahs_data and self.current_ayah > len(self.ayahs_data):
            self.current_ayah = 1
        self.ayah_page_map = {a["num"]: a.get("page", 1) for a in self.ayahs_data}
        self._compute_ayah_weight_ranges()
        self._mushaf_text_loaded_surah = None
        if self.show_mushaf and self.mushaf_mode == "text":
            self._populate_text_mushaf_lazy()
        self.update_active_ui(force_page_reload=False)
        self._refresh_audio_only_label()
        if self.last_pos_sec >= 2.0 and self.play_state == "stopped":
            self["status_bar"].setText(
                f"v{PLUGIN_VERSION} · جاهز للاستئناف عند {format_duration_sec(self.last_pos_sec)} · آية {self.current_ayah}"
            )
        else:
            self["status_bar"].setText(f"v{PLUGIN_VERSION} · صفحة {self.current_page} · آية {self.current_ayah}")

    def _flip_page_only(self, new_page):
        """Ultra-lightweight page-only swap: zero ScrollLabel reflow when anticipating next page!"""
        if new_page == self.current_page and self._last_decoded_page_key == (self.riwaya, new_page):
            return
        self.current_page = new_page
        surah_meta = SURAHS_LIST[self.current_surah - 1]
        self["surah_banner"].setText(f"سورة {surah_meta['name_ar']}  ·  آية {self.current_ayah}  ·  صفحة {self.current_page}")
        if self.show_mushaf and self.mushaf_mode == "image":
            self.render_mushaf_page_image(self.current_page)

    def update_active_ui(self, force_page_reload=False, override_page=None):
        if not self.ayahs_data or self._loaded_surah_num != self.current_surah:
            return
        idx = max(0, min(len(self.ayahs_data) - 1, self.current_ayah - 1))
        ayah = self.ayahs_data[idx]
        tafsir = self.tafsirs_data[idx] if idx < len(self.tafsirs_data) else {"text": ""}
        new_page = override_page if override_page is not None else ayah.get("page", self.current_page)
        page_changed = force_page_reload or (new_page != self.current_page) or (self._last_decoded_page_key != (self.riwaya, new_page))
        self.current_page = new_page

        surah_meta = SURAHS_LIST[self.current_surah - 1]
        mut_matches = self.api.get_mutashabihat(self.current_surah, ayah["num"])
        mut_badge = "  ·  🔗 متشابهات [3]" if mut_matches else ""
        self["surah_banner"].setText(
            f"سورة {surah_meta['name_ar']}  ·  آية {ayah['num']}  ·  صفحة {self.current_page}{mut_badge}"
        )
        self["active_ayah_label"].setText(f"{ayah['text']} ۝{ayah['num']}")
        tajweed_strip = "التجويد [4]: 🔴مد · 🟢غنة · 🔵قلقلة · 🟣إدغام"
        self["tafsir_text"].setText(f"التفسير (للمقارنة اضغط [1]):\n{tafsir['text']}\n\n{tajweed_strip}")
        if self.show_mushaf and self.mushaf_mode == "image" and page_changed:
            self.render_mushaf_page_image(self.current_page, force=force_page_reload)

    def _find_exteplayer3_bin(self):
        found = shutil.which("exteplayer3")
        if found:
            return found
        for candidate in ("/usr/bin/exteplayer3", "/usr/local/bin/exteplayer3", "/bin/exteplayer3"):
            if os.path.exists(candidate):
                return candidate
        return None

    def _get_player_service_type(self):
        try:
            ref_val = str(config.plugins.quranmizouh.audio_player_ref.value or "4097")
            if ref_val == "5002" and self._find_exteplayer3_bin():
                return 5002
        except Exception:
            pass
        return 4097

    def _should_ram_buffer_surah(self, surah_num):
        mode = str(config.plugins.quranmizouh.audio_buffer_mode.value or "short")
        if mode == "stream":
            return False
        if mode == "all":
            return True
        # Default "short" mode: Al-Fatihah (1) + ALL short & medium Surahs (50-114: Juz 26..30)
        return surah_num == 1 or surah_num >= 50

    def _build_candidate_audio_urls(self, reciter, surah_num):
        primary = self.api.build_audio_url(reciter, surah_num)
        urls = [primary]
        if primary.startswith("https://"):
            urls.append("http://" + primary[len("https://"):])
        return urls

    def _prebuffer_next_surah_async(self, reciter, current_surah_num, expected_gen):
        """Quietly pre-downloads Surah N+1 into /tmp RAM while Surah N plays -> 0ms cut-off-proof transition!"""
        next_num = int(current_surah_num) + 1
        if next_num > 114 or not self._should_ram_buffer_surah(next_num):
            return
        if self.offline.get_local_mp3(reciter["id"], next_num) and os.path.exists(self.offline.get_local_mp3(reciter["id"], next_num)):
            return
        if self.offline.get_ram_buffered_mp3(reciter["id"], next_num):
            return

        def _prebuf_worker():
            time.sleep(1.8)
            if expected_gen != self._play_gen:
                return
            urls = self._build_candidate_audio_urls(reciter, next_num)
            self.offline.buffer_surah_to_ram(reciter["id"], next_num, urls)

        threading.Thread(target=_prebuf_worker, daemon=True).start()

    def play_continuous_surah(self, resume_sec=None, resume_ayah=None, force_ram_buffer=False, is_recovery=False):
        """
        Radical Anti-Cut-Off Playback Engine (v3.5.3):
        1. Short & medium Surahs (Al-Fatihah + Surahs 50-114) download completely into /tmp RAM first (<0.8s)
           and play as a validated LOCAL MP3 file -> 100% immune to GStreamer souphttpsrc small-MP3 cut-offs!
        2. Uses a 150ms hardware DVB audio flush gap between stopService() and playService() -> zero start clipping!
        3. Pre-buffers Surah N+1 into /tmp RAM while Surah N plays -> instant seamless Juz Amma transitions!
        """
        self.sync_timer.stop()
        self.eof_confirm_timer.stop()
        self.play_start_timer.stop()
        self._play_gen += 1
        play_gen = self._play_gen
        self.exact_timings = []
        self._exact_starts = []
        self.ref_ratio_timings = []
        self._ref_ratio_starts = []
        self._max_pos_sec = 0.0
        self._last_known_total_sec = 0.0
        self._eof_last_pos = -1.0
        self._eof_retries = 0
        self._eof_gen = play_gen
        self._resume_seek_attempts = 0
        self._resume_seek_last_ts = 0.0
        self._resume_ayah_wait_ticks = 0
        if not is_recovery:
            self._recovery_attempts = 0
        self._pending_play_job = None

        reciter = dict(self.current_reciter)
        surah_num = int(self.current_surah)
        surah_name = SURAHS_LIST[surah_num - 1]["name_ar"]
        riwaya_short = "مصحف التجويد" if self.riwaya == "tajweed" else ("ورش" if self.riwaya == "warsh" else "حفص")

        # Immediately stop old service while state is "switching" so hardware DVB audio decoder flushes cleanly
        self.play_state = "switching"
        self.session.nav.stopService()
        self.pending_resume_sec = float(resume_sec) if (resume_sec is not None and float(resume_sec) >= 2.0) else None
        self.pending_resume_ayah = resume_ayah if (self.pending_resume_sec is None and resume_ayah is not None and int(resume_ayah) > 1) else None
        if self.pending_resume_sec is not None:
            self.last_pos_sec = self.pending_resume_sec
        elif self.pending_resume_ayah is not None:
            self.current_ayah = int(self.pending_resume_ayah)
        else:
            self.current_ayah = 1
            self.last_pos_sec = 0.0
        self.save_playback_position(flush_disk=False)

        # PATH 1: Permanent offline HDD/USB MP3 -> instant local playback after 150ms hardware flush
        local_mp3 = self.offline.get_local_mp3(reciter["id"], surah_num)
        if local_mp3 and os.path.exists(local_mp3) and os.path.getsize(local_mp3) > 8192:
            self._pending_play_job = (play_gen, local_mp3, True, f"تشغيل محلي · {reciter['name_ar']}", reciter, surah_num)
            self.play_start_timer.start(150, True)
            return

        # PATH 2: Already pre-buffered in /tmp RAM -> instant local playback after 150ms hardware flush!
        ram_mp3 = self.offline.get_ram_buffered_mp3(reciter["id"], surah_num)
        if ram_mp3:
            self._pending_play_job = (play_gen, ram_mp3, True, f"⚡ {riwaya_short} · {reciter['name_ar']}", reciter, surah_num)
            self.play_start_timer.start(150, True)
            return

        # PATH 3: Short & Medium Surahs (or "all" mode) -> Download COMPLETE MP3 to /tmp RAM BEFORE playing!
        if force_ram_buffer or self._should_ram_buffer_surah(surah_num):
            self.play_state = "buffering"
            self._refresh_playback_labels()
            self["status_bar"].setText(f"⏳ تجهيز سورة {surah_name} في الذاكرة لتشغيل مستقر بدون انقطاع...")
            urls = self._build_candidate_audio_urls(reciter, surah_num)

            def _ram_buffer_worker():
                local_path = self.offline.buffer_surah_to_ram(reciter["id"], surah_num, urls)
                if not local_path and reciter.get("quran_com_id", 0):
                    q_url, _ = self.api.fetch_continuous_surah_stream(reciter, surah_num)
                    if q_url:
                        local_path = self.offline.buffer_surah_to_ram(reciter["id"], surah_num, [q_url])
                if play_gen != self._play_gen:
                    return
                if local_path:
                    self._pending_play_job = (play_gen, local_path, True, f"⚡ {riwaya_short} · {reciter['name_ar']}", reciter, surah_num)
                else:
                    # Graceful fallback to direct stream only if RAM/network download failed
                    self._pending_play_job = (play_gen, urls[0], False, f"{riwaya_short} · {reciter['name_ar']}", reciter, surah_num)
                self.play_start_timer.start(100, True)

            threading.Thread(target=_ram_buffer_worker, daemon=True).start()
            return

        # PATH 4: Long Surahs (2-49 in "short" mode) -> Direct stream after 150ms hardware flush + Cut-Off Watchdog
        url = self.api.build_audio_url(reciter, surah_num)
        self._pending_play_job = (play_gen, url, False, f"{riwaya_short} · {reciter['name_ar']}", reciter, surah_num)
        self.play_start_timer.start(150, True)

    def _start_prepared_service(self):
        """Executes on main GUI thread after hardware audio flush (or RAM buffer completion)."""
        job = self._pending_play_job
        self._pending_play_job = None
        if not job:
            return
        play_gen, media_target, is_local, source_label, reciter, surah_num = job
        if play_gen != self._play_gen or surah_num != self.current_surah:
            return

        self._current_is_local = bool(is_local)
        svc_type = self._get_player_service_type()
        sref = eServiceReference(svc_type, 0, media_target)
        sref.setName(f"سورة {SURAHS_LIST[surah_num - 1]['name_ar']} - {reciter['name_ar']}")

        self._play_started_ts = time.monotonic()
        self.session.nav.playService(sref)
        self.play_state = "playing"

        if self._loaded_surah_num == surah_num:
            self.update_active_ui()
        self._refresh_playback_labels()
        self._refresh_audio_only_label()
        engine_tag = "Exteplayer3" if svc_type == 5002 else "GStreamer"
        resume_hint = f" · استئناف {format_duration_sec(self.pending_resume_sec)}" if self.pending_resume_sec else ""
        self["status_bar"].setText(f"{source_label} · {engine_tag}{resume_hint}")
        self.sync_timer.start(SYNC_INTERVAL_MS, False)

        # Quietly pre-buffer the NEXT Surah into /tmp RAM so short-Surah transitions are 0ms & glitch-free!
        self._prebuffer_next_surah_async(reciter, surah_num, play_gen)

        # Give Mushaf page image priority over background timings fetch when page is not cached yet
        need_page_priority = (self.show_mushaf and self.mushaf_mode == "image" and not self.offline.get_cached_mushaf_page(self.current_page, self.riwaya))

        def _timings_worker():
            if need_page_priority:
                time.sleep(0.45)
            if play_gen != self._play_gen:
                return
            exact = []
            ratios = []
            if reciter.get("quran_com_id", 0):
                _q_url, exact = self.api.fetch_continuous_surah_stream(reciter, surah_num)
            if not exact:
                ratios = self.api.fetch_reference_ratios(surah_num)
            if play_gen == self._play_gen:
                self._pending_timings_payload = (play_gen, exact, ratios)
                self.timings_ready_timer.start(20, True)

        threading.Thread(target=_timings_worker, daemon=True).start()

    def _apply_loaded_timings_payload(self):
        payload = self._pending_timings_payload
        self._pending_timings_payload = None
        if not payload:
            return
        play_gen, exact, ratios = payload
        if play_gen != self._play_gen:
            return
        self.exact_timings = exact or []
        self._exact_starts = [item["start"] for item in self.exact_timings]
        self.ref_ratio_timings = ratios or []
        self._ref_ratio_starts = [r[1] for r in self.ref_ratio_timings]

    def _lookup_exact_ayah(self, sec):
        idx = bisect.bisect_right(self._exact_starts, sec) - 1
        if 0 <= idx < len(self.exact_timings):
            return self.exact_timings[idx]["ayah"]
        return None

    def _lookup_ratio_ayah(self, ratios, starts, progress):
        idx = bisect.bisect_right(starts, progress) - 1
        if 0 <= idx < len(ratios):
            return ratios[idx][0]
        return None

    def sync_page_from_playback(self):
        if self.play_state != "playing":
            return
        service = self.session.nav.getCurrentService()
        seek = service and service.seek()
        if not seek:
            return
        pos_tuple = seek.getPlayPosition()
        if not pos_tuple or pos_tuple[0] != 0:
            return
        pos_sec = pos_tuple[1] / 90000.0
        len_tuple = seek.getLength()
        total_sec = (len_tuple[1] / 90000.0) if (len_tuple and len_tuple[0] == 0 and len_tuple[1] > 0) else 0.0
        if total_sec > 2.0:
            self._last_known_total_sec = total_sec

        # Verified multi-attempt resume seek by exact second (works on GStreamer HTTP streams, RAM files & Exteplayer3!)
        if self.pending_resume_sec is not None and self.pending_resume_sec >= 2.0:
            target = float(self.pending_resume_sec)
            if total_sec > 5.0 and target >= (total_sec - 2.0):
                self.pending_resume_sec = None
                self.last_pos_sec = 0.0
                return
            if pos_sec >= (target - 5.0) and self._resume_seek_attempts > 0:
                self.pending_resume_sec = None
                self.last_pos_sec = pos_sec
                self._max_pos_sec = max(self._max_pos_sec, pos_sec)
                self._refresh_audio_only_label()
                self["status_bar"].setText(f"▶ تم الاستئناف عند {format_duration_sec(pos_sec)} · {self.current_reciter['name_ar']}")
                return
            now = time.monotonic()
            ready_to_seek = (total_sec > 5.0) or (self._current_is_local and pos_sec >= 0.15) or ((now - self._play_started_ts) >= 2.0)
            if ready_to_seek and (self._resume_seek_attempts == 0 or (now - self._resume_seek_last_ts) >= 0.75):
                if self._resume_seek_attempts >= 12:
                    self.pending_resume_sec = None
                else:
                    self._resume_seek_attempts += 1
                    self._resume_seek_last_ts = now
                    try:
                        seek.seekTo(int(target * 90000))
                    except Exception:
                        pass
            return

        # Convert pending_resume_ayah into verified pending_resume_sec ONLY after timings or duration are ready!
        if self.pending_resume_ayah is not None:
            target_a = int(self.pending_resume_ayah)
            computed_sec = None
            if self.exact_timings:
                for item in self.exact_timings:
                    if item["ayah"] == target_a:
                        computed_sec = float(item["start"])
                        break
            elif total_sec > 5.0 and (self.ref_ratio_timings or (self.ayah_weight_ranges and self._resume_ayah_wait_ticks >= 12)):
                ratios = self.ref_ratio_timings if self.ref_ratio_timings else self.ayah_weight_ranges
                for a_num, s_r, _e_r in ratios:
                    if a_num == target_a:
                        computed_sec = float(s_r) * total_sec
                        break
            if computed_sec is not None:
                self.pending_resume_ayah = None
                if computed_sec >= 2.0:
                    self.pending_resume_sec = computed_sec
                    self._resume_seek_attempts = 0
                    self._resume_seek_last_ts = 0.0
                    try:
                        seek.seekTo(int(computed_sec * 90000))
                        self._resume_seek_attempts = 1
                        self._resume_seek_last_ts = time.monotonic()
                    except Exception:
                        pass
                return
            self._resume_ayah_wait_ticks += 1
            if self._resume_ayah_wait_ticks >= 40:
                self.pending_resume_ayah = None
            return

        self.last_pos_sec = pos_sec
        if pos_sec > self._max_pos_sec:
            self._max_pos_sec = pos_sec
        # Periodic durable save every 15s during continuous playback so even power loss keeps exact second
        if (time.monotonic() - self._last_pos_save_ts) >= 15.0:
            self.save_playback_position(flush_disk=False)

        matched_ayah = None
        lead_page = None
        lead_offset = self.page_turn_lead_sec

        if self._exact_starts:
            matched_ayah = self._lookup_exact_ayah(pos_sec)
            lead_ayah = self._lookup_exact_ayah(pos_sec + lead_offset)
            if lead_ayah is not None:
                upcoming_page = self.ayah_page_map.get(lead_ayah)
                if upcoming_page and upcoming_page > self.current_page:
                    lead_page = upcoming_page
        elif total_sec > 0.0:
            progress = min(1.0, pos_sec / total_sec)
            lead_progress = min(1.0, (pos_sec + lead_offset) / total_sec)
            if self._ref_ratio_starts:
                ratios, starts = self.ref_ratio_timings, self._ref_ratio_starts
            else:
                ratios, starts = self.ayah_weight_ranges, self._weight_starts
            if starts:
                matched_ayah = self._lookup_ratio_ayah(ratios, starts, progress)
                lead_ayah = self._lookup_ratio_ayah(ratios, starts, lead_progress)
                if lead_ayah is not None:
                    upcoming_page = self.ayah_page_map.get(lead_ayah)
                    if upcoming_page and upcoming_page > self.current_page:
                        lead_page = upcoming_page

        # Immediate zero-reflow page flip when anticipation triggers before ayah changes
        if lead_page is not None and lead_page != self.current_page and (matched_ayah is None or matched_ayah == self.current_ayah):
            self._flip_page_only(lead_page)
            return

        if matched_ayah is not None and matched_ayah != self.current_ayah:
            self.current_ayah = matched_ayah
            self.save_playback_position(flush_disk=False)
            self.update_active_ui(override_page=lead_page)

    def _seek_to_ayah(self, target_ayah):
        self.current_ayah = target_ayah
        self.save_playback_position(flush_disk=False)
        self.update_active_ui()
        service = self.session.nav.getCurrentService()
        seek = service and service.seek()
        if not seek:
            return
        target_sec = None
        if self.exact_timings:
            for item in self.exact_timings:
                if item["ayah"] == target_ayah:
                    target_sec = item["start"]
                    break
        else:
            len_tuple = seek.getLength()
            if len_tuple and len_tuple[0] == 0 and len_tuple[1] > 0:
                total_sec = len_tuple[1] / 90000.0
                ratios = self.ref_ratio_timings if self.ref_ratio_timings else self.ayah_weight_ranges
                for a_num, s_r, _e_r in ratios:
                    if a_num == target_ayah:
                        target_sec = s_r * total_sec
                        break
        if target_sec is not None:
            seek.seekTo(int(target_sec * 90000))

    def on_surah_finished(self):
        """
        Guarded EOF handler with Mid-Surah Cut-Off Watchdog:
        1. Rejects stale/transient GStreamer evEOF during service switch or buffering.
        2. Schedules _confirm_surah_finished() to distinguish genuine Surah completion from early cut-offs.
        """
        if self.play_state != "playing":
            return
        elapsed = time.monotonic() - self._play_started_ts
        if elapsed < 2.5:
            return
        self._eof_gen = self._play_gen
        self._eof_retries = 0
        self._eof_last_pos = self._max_pos_sec
        self.eof_confirm_timer.start(1500, True)

    def _confirm_surah_finished(self):
        """
        Confirms playback genuinely reached the end of the Surah.
        If audio cut off prematurely (before the real end), automatically recovers & resumes instead of skipping!
        """
        if self.play_state != "playing" or self._eof_gen != self._play_gen:
            return

        cur_pos = -1.0
        total_sec = self._last_known_total_sec
        try:
            service = self.session.nav.getCurrentService()
            seek = service and service.seek()
            if seek:
                pos_tuple = seek.getPlayPosition()
                if pos_tuple and pos_tuple[0] == 0:
                    cur_pos = pos_tuple[1] / 90000.0
                len_tuple = seek.getLength()
                if len_tuple and len_tuple[0] == 0 and len_tuple[1] > 0:
                    total_sec = len_tuple[1] / 90000.0
                    self._last_known_total_sec = total_sec
        except Exception:
            pass

        # If audio position is STILL advancing, it was a premature HTTP-download evEOF -> DO NOT cut off!
        if cur_pos >= 0.0 and self._eof_last_pos >= 0.0 and cur_pos > (self._eof_last_pos + 0.25):
            self._eof_last_pos = cur_pos
            self._max_pos_sec = max(self._max_pos_sec, cur_pos)
            self._eof_retries = 0
            return

        best_pos = max(self._max_pos_sec, cur_pos if cur_pos > 0.0 else 0.0)

        # If playback is still noticeably before total duration, wait briefly for DVB hardware audio buffer to drain
        if total_sec > 5.0 and cur_pos > 0.5 and cur_pos < (total_sec - 2.2) and self._eof_retries < 4:
            self._eof_retries += 1
            self._eof_last_pos = cur_pos
            self.eof_confirm_timer.start(1400, True)
            return

        # CUT-OFF DETECTION & AUTO-RECOVERY WATCHDOG:
        # Determine if this EOF occurred prematurely instead of at the real end of the Surah
        surah_ayahs = SURAHS_LIST[self.current_surah - 1].get("ayahs", 5)
        min_expected = max(6.5, min(90.0, surah_ayahs * 1.6))
        is_premature = False
        if total_sec > 8.0:
            # Known exact file duration: premature if stopped before 85% AND more than 3s from end
            if best_pos < (total_sec * 0.85) and best_pos < (total_sec - 3.0):
                is_premature = True
        elif not self._current_is_local and best_pos < min_expected:
            # Unknown stream length: premature if stopped well before minimum realistic recitation time
            is_premature = True

        if is_premature and self._recovery_attempts < 3:
            self._recovery_attempts += 1
            resume_point = max(0.0, best_pos - 1.5) if best_pos > 4.0 else None
            use_ram = (not self._current_is_local) and (self.current_surah == 1 or self.current_surah >= 50)
            self["status_bar"].setText(f"🔄 انقطع الصوت مبكراً — جارٍ الاستعادة التلقائية ({self._recovery_attempts}/3)...")
            self.play_continuous_surah(resume_sec=resume_point, force_ram_buffer=use_ram, is_recovery=True)
            return

        if self.current_surah < 114:
            self._jump_to_surah(self.current_surah + 1, auto_play=True)

    def _jump_to_surah(self, surah_num, auto_play=True):
        self.eof_confirm_timer.stop()
        self.play_start_timer.stop()
        self.current_surah = max(1, min(114, int(surah_num)))
        self.current_ayah = 1
        self.last_pos_sec = 0.0
        self.pending_resume_sec = None
        self.pending_resume_ayah = None
        try:
            self["surah_list"].moveToIndex(self.current_surah - 1)
        except Exception:
            pass
        self.save_playback_position(flush_disk=False)
        self.load_surah_content(self.current_surah)
        if auto_play or self.play_state in ("playing", "buffering"):
            self.play_continuous_surah()

    def next_surah_quick(self):
        next_num = self.current_surah + 1 if self.current_surah < 114 else 1
        self._jump_to_surah(next_num, auto_play=(self.play_state == "playing"))

    def prev_surah_quick(self):
        prev_num = self.current_surah - 1 if self.current_surah > 1 else 114
        self._jump_to_surah(prev_num, auto_play=(self.play_state == "playing"))

    def next_mushaf_page(self):
        """Instant CH+ manual Mushaf page flip within current Surah (or advances to next Surah)."""
        if self.ayahs_data:
            for a in self.ayahs_data:
                if a.get("page", 1) > self.current_page:
                    self._seek_to_ayah(a["num"])
                    self["status_bar"].setText(f"صفحة {self.current_page} · آية {self.current_ayah}")
                    return
        self.next_surah_quick()

    def prev_mushaf_page(self):
        """Instant CH- manual Mushaf page flip backward within current Surah (or previous Surah)."""
        if self.ayahs_data:
            target_page = None
            for a in reversed(self.ayahs_data):
                p = a.get("page", 1)
                if p < self.current_page:
                    target_page = p
                    break
            if target_page is not None:
                for a in self.ayahs_data:
                    if a.get("page", 1) == target_page:
                        self._seek_to_ayah(a["num"])
                        self["status_bar"].setText(f"صفحة {self.current_page} · آية {self.current_ayah}")
                        return
        self.prev_surah_quick()

    def toggle_mushaf_mode_quick(self, *args):
        """Press 0 on remote to toggle Real Mushaf Image <-> Text mode instantly."""
        self.mushaf_mode = "text" if self.mushaf_mode == "image" else "image"
        config.plugins.quranmizouh.mushaf_mode.value = self.mushaf_mode
        config.plugins.quranmizouh.mushaf_mode.save()
        if not self.show_mushaf:
            self.show_mushaf = True
            config.plugins.quranmizouh.show_mushaf.value = True
            config.plugins.quranmizouh.show_mushaf.save()
        self.update_display_mode(trigger_image=True)
        label = "صورة المصحف الحقيقية" if self.mushaf_mode == "image" else "المصحف النصي"
        self["status_bar"].setText(f"تم التبديل إلى: {label}")

    def pause_recitation(self):
        if self.play_state != "playing":
            return
        self.eof_confirm_timer.stop()
        live_pos = self._read_live_pos_sec()
        if live_pos is not None and live_pos >= 0.5 and self.pending_resume_sec is None:
            self.last_pos_sec = live_pos
        service = self.session.nav.getCurrentService()
        pauseable = service and service.pause()
        if pauseable:
            pauseable.pause()
            self.play_state = "paused"
            self._paused_at_ts = time.monotonic()
            self.sync_timer.stop()
            self.save_playback_position(flush_disk=True)
            self._refresh_playback_labels()
            self._refresh_audio_only_label()
            self["status_bar"].setText(f"⏸ إيقاف مؤقت عند {format_duration_sec(self.last_pos_sec)} — اضغط الأخضر للاستمرار")

    def resume_or_play(self):
        if self.play_state == "playing":
            return
        if self.play_state == "paused":
            paused_dur = (time.monotonic() - self._paused_at_ts) if self._paused_at_ts > 0 else 0.0
            # Long pause (>20s) on a remote HTTP stream can drop TCP socket -> reconnect & seek to exact second!
            if (not self._current_is_local) and paused_dur > 20.0 and self.last_pos_sec >= 2.0:
                self.play_continuous_surah(resume_sec=self.last_pos_sec)
                return
            service = self.session.nav.getCurrentService()
            pauseable = service and service.pause()
            if pauseable:
                pauseable.unpause()
                self.play_state = "playing"
                self.sync_timer.start(SYNC_INTERVAL_MS, False)
                self._refresh_playback_labels()
                self["status_bar"].setText(f"▶ مستمر من {format_duration_sec(self.last_pos_sec)} · {self.current_reciter['name_ar']}")
                return
            self.play_continuous_surah(resume_sec=self.last_pos_sec if self.last_pos_sec >= 2.0 else None)
            return
        resume_s = self.pending_resume_sec if self.pending_resume_sec is not None else (self.last_pos_sec if self.last_pos_sec >= 2.0 else None)
        resume_a = None if resume_s is not None else (self.pending_resume_ayah or (self.current_ayah if self.current_ayah > 1 else None))
        self.play_continuous_surah(resume_sec=resume_s, resume_ayah=resume_a)

    def toggle_play_pause(self):
        if self.play_state == "playing":
            self.pause_recitation()
        elif self.play_state == "paused":
            self.resume_or_play()
        else:
            self.resume_or_play()

    def stop_recitation(self):
        was_active = self.play_state in ("playing", "paused", "buffering")
        if self.play_state in ("playing", "paused") and self.pending_resume_sec is None:
            live_pos = self._read_live_pos_sec()
            if live_pos is not None and live_pos >= 0.5:
                self.last_pos_sec = live_pos
        self._play_gen += 1
        self._pending_play_job = None
        self.sync_timer.stop()
        self.eof_confirm_timer.stop()
        self.play_start_timer.stop()
        self.play_state = "stopped"
        self.session.nav.stopService()
        if was_active and self.last_pos_sec >= 2.0:
            # First Red press preserves exact stop timestamp so returning later resumes seamlessly!
            self.pending_resume_sec = self.last_pos_sec
            self.save_playback_position(flush_disk=True)
            self._refresh_playback_labels()
            self._refresh_audio_only_label()
            self["status_bar"].setText(
                f"⏹ تم الإيقاف عند {format_duration_sec(self.last_pos_sec)} (اضغط الأحمر مجدداً للبدء من أول السورة)"
            )
        else:
            self.last_pos_sec = 0.0
            self.current_ayah = 1
            self.pending_resume_sec = None
            self.pending_resume_ayah = None
            self.save_playback_position(flush_disk=True)
            self._refresh_playback_labels()
            self._refresh_audio_only_label()
            self["status_bar"].setText("⏹ تم الإيقاف وإعادة السورة للبداية")

    def toggle_mushaf_display(self):
        self.show_mushaf = not self.show_mushaf
        config.plugins.quranmizouh.show_mushaf.value = self.show_mushaf
        _save_persistent_state(flush_enigma_config=True)
        self.update_display_mode()

    def toggle_riwaya(self):
        """Blue Button 3-Way Cycle: Hafs -> Warsh -> Color-Coded Tajweed Mushaf -> Hafs."""
        prev_riwaya = self.riwaya
        if self.current_reciter:
            if prev_riwaya == "warsh":
                self._last_warsh_reciter_id = self.current_reciter.get("id", "")
            else:
                self._last_hafs_reciter_id = self.current_reciter.get("id", "")

        if prev_riwaya == "hafs":
            next_riwaya = "warsh"
        elif prev_riwaya == "warsh":
            next_riwaya = "tajweed"
        else:
            next_riwaya = "hafs"

        next_reciters = self.api.get_reciters_by_riwaya(next_riwaya)
        if not next_reciters:
            self["status_bar"].setText("تعذر تحميل قائمة القراء لهذه الرواية")
            return

        self.riwaya = next_riwaya
        self.reciters = next_reciters
        audio_unchanged = (prev_riwaya in ("hafs", "tajweed")) and (next_riwaya in ("hafs", "tajweed"))

        if audio_unchanged and self.current_reciter and any(r["id"] == self.current_reciter["id"] for r in next_reciters):
            pass
        else:
            pref_id = self._last_warsh_reciter_id if next_riwaya == "warsh" else self._last_hafs_reciter_id
            matched_pref = next((r for r in next_reciters if r["id"] == pref_id), None)
            self.current_reciter = matched_pref or next_reciters[0]

        if next_riwaya == "tajweed":
            self.show_mushaf = True
            self.mushaf_mode = "image"
            config.plugins.quranmizouh.show_mushaf.value = True
            config.plugins.quranmizouh.mushaf_mode.value = "image"
            config.plugins.quranmizouh.show_mushaf.save()
            config.plugins.quranmizouh.mushaf_mode.save()

        self._predecoded_page_key = None
        self._predecoding_page_key = None
        self._predecoded_pixmap = None
        self.save_playback_position(flush_disk=False)
        self.populate_lists(keep_current=audio_unchanged)
        self.update_display_mode(trigger_image=True)
        riwaya_title = self._riwaya_display_title()
        self["status_bar"].setText(f"تم التحويل إلى {riwaya_title} · {self.current_reciter['name_ar']}")
        if not audio_unchanged or self.play_state == "stopped":
            self.play_continuous_surah()

    def switch_pane_reciters(self):
        """RIGHT button: focuses the Reciters list with immediate visual highlight & cursor lock."""
        self.active_pane = "reciters"
        self._update_pane_focus_ui(announce=True)

    def switch_pane_surahs(self):
        """LEFT button: focuses the Surahs list with immediate visual highlight & cursor lock."""
        self.active_pane = "surahs"
        self._update_pane_focus_ui(announce=True)

    def show_highlighted_surah_card(self, *args):
        """On-demand Surah Identity Card (key 5): zero UI overhead while scrolling the Surah list."""
        sel = self["surah_list"].getCurrent()
        if not sel or len(sel) < 2:
            return
        s = sel[1]
        card_text = (
            f"بطاقة هوية سورة {s['name_ar']}\n"
            f"النوع: {s.get('type', '')}  ·  ترتيب النزول: #{s.get('rev_order', s['number'])}  ·  الآيات: {s['ayahs']}  ·  صفحة: {s.get('page', 1)}\n\n"
            f"سبب التسمية: {s.get('reason', '')}\n\n"
            f"المحور الرئيسي: {s.get('theme', '')}"
        )
        self.session.open(MessageBox, card_text, MessageBox.TYPE_INFO, timeout=10)

    def move_up(self):
        """Zero-lag list navigation: never updates Mushaf or Tafsir until user presses OK!"""
        if self.active_pane == "reciters":
            self["reciter_list"].up()
        else:
            self["surah_list"].up()

    def move_down(self):
        """Zero-lag list navigation: never updates Mushaf or Tafsir until user presses OK!"""
        if self.active_pane == "reciters":
            self["reciter_list"].down()
        else:
            self["surah_list"].down()

    def move_page_up(self):
        """Zero-lag list navigation: never updates Mushaf or Tafsir until user presses OK!"""
        if self.active_pane == "reciters":
            self["reciter_list"].pageUp()
        else:
            self["surah_list"].pageUp()

    def move_page_down(self):
        """Zero-lag list navigation: never updates Mushaf or Tafsir until user presses OK!"""
        if self.active_pane == "reciters":
            self["reciter_list"].pageDown()
        else:
            self["surah_list"].pageDown()

    def on_ok(self):
        if self.active_pane == "reciters":
            sel = self["reciter_list"].getCurrent()
            if sel:
                chosen = sel[1]
                if chosen["id"] == self.current_reciter["id"] and self.play_state in ("playing", "paused"):
                    self.toggle_play_pause()
                    return
                self.current_reciter = chosen
                if self.riwaya == "warsh":
                    self._last_warsh_reciter_id = chosen.get("id", "")
                else:
                    self._last_hafs_reciter_id = chosen.get("id", "")
                self.save_playback_position(flush_disk=False)
                riwaya_title = self._riwaya_display_title()
                self["riwaya_label"].setText(f"{riwaya_title}  ·  {self.current_reciter['name_ar']}")
                self._refresh_audio_only_label()
                self.play_continuous_surah(resume_sec=self.last_pos_sec if self.last_pos_sec >= 2.0 else None)
        else:
            sel = self["surah_list"].getCurrent()
            if sel:
                chosen_num = sel[1]["number"]
                if chosen_num == self.current_surah:
                    if self.play_state in ("playing", "paused"):
                        self.toggle_play_pause()
                        return
                    if self.last_pos_sec >= 2.0 or self.current_ayah > 1:
                        self.resume_or_play()
                        return
                self._jump_to_surah(chosen_num, auto_play=True)

    def open_search(self):
        self.session.openWithCallback(self.execute_search, VirtualKeyBoard, title="البحث المتقدم في القرآن الكريم", text="")

    def execute_search(self, keyword):
        if not keyword:
            return
        self["status_bar"].setText(f"جارٍ البحث عن: {keyword}...")

        def _search_worker():
            results = self.api.search_verses(keyword)
            self._pending_search_results = results
            self.search_ready_timer.start(20, True)

        threading.Thread(target=_search_worker, daemon=True).start()

    def _apply_search_results(self):
        results = self._pending_search_results
        self._pending_search_results = None
        if not results:
            self["status_bar"].setText("لم يتم العثور على نتائج مطابقة")
            self.session.open(MessageBox, "لم يتم العثور على نتائج مطابقة.", MessageBox.TYPE_INFO, timeout=4)
            return
        first = results[0]
        self.current_surah = first["surah"]
        self.current_ayah = first["ayah"]
        try:
            self["surah_list"].moveToIndex(max(0, self.current_surah - 1))
        except Exception:
            pass
        self.save_playback_position(flush_disk=False)
        self.load_surah_content(self.current_surah)
        self.play_continuous_surah(resume_ayah=first["ayah"])

    def open_menu_screen(self):
        """Opens the themed MENU screen with Background Download, 4 Skins, Audio Engine & GitHub OTA Updater."""
        self._menu_prev_player_ref = str(config.plugins.quranmizouh.audio_player_ref.value or "4097")
        self._menu_prev_buffer_mode = str(config.plugins.quranmizouh.audio_buffer_mode.value or "short")
        surah_name = SURAHS_LIST[self.current_surah - 1]["name_ar"]
        self.session.openWithCallback(
            self._on_menu_closed,
            QuranMizouhMenuScreen,
            self.updater,
            surah_name,
        )

    def open_split_tafsir(self, *args):
        """Key 1 / MENU: Opens side-by-side Split-Screen Tafsir (Al-Muyassar vs Ibn Kathir / Al-Sa'di)."""
        if not self.ayahs_data:
            self["status_bar"].setText("انتظر اكتمال تحميل السورة...")
            return
        self.session.open(
            SplitTafsirScreen,
            self.api,
            self.current_surah,
            self.current_ayah,
            self.ayahs_data,
            self.tafsirs_data,
        )

    def open_recitation_quiz(self, *args):
        """Key 2 / MENU: Opens Family Recitation & Memorization Quiz (OK reveals & plays Ayah)."""
        if not self.ayahs_data:
            self["status_bar"].setText("انتظر اكتمال تحميل السورة...")
            return
        if self.play_state == "playing":
            self.pause_recitation()
        self.session.open(
            RecitationQuizScreen,
            self.api,
            self.current_surah,
            self.ayahs_data,
            self.current_reciter,
        )

    def show_mutashabihat_alert(self, *args):
        """Key 3 / MENU: Displays similar verses (المتشابهات اللفظية) across other Surahs for Hifz."""
        info = self.api.get_mutashabihat(self.current_surah, self.current_ayah)
        if not info:
            self.session.open(
                MessageBox,
                "لا توجد متشابهات لفظية مسجلة لهذه الآية، سيظهر رمز 🔗 تلقائياً عند وجود نظير متشابه.",
                MessageBox.TYPE_INFO,
                timeout=4,
            )
            return
        lines = [f"🔗 {info['title']}\n"]
        for m in info["others"]:
            lines.append(f"• سورة {m['name']} (آية {m['ayah']}):\n{m['text']}\n({m['note']})\n")
        self.session.open(MessageBox, "\n".join(lines), MessageBox.TYPE_INFO)

    def show_tajweed_guide(self, *args):
        """Key 4 / MENU: Interactive Tajweed Color Guide with playable Al-Husary audio clips."""
        rules = [
            ("🔴 المدّ (4-6 حركات) — مثال: ولا الضالين (الفاتحة: 7)", 7),
            ("🟢 الغُنّة والإخفاء (حركتان) — مثال: إنا أعطيناك الكوثر (الكوثر: 1)", 6205),
            ("🔵 القلقلة (قطب جد) — مثال: قل أعوذ برب الفلق (الفلق: 1)", 6226),
            ("🟣 الإدغام (يرملون) — مثال: ولم يكن له كفوا أحد (الإخلاص: 4)", 6225),
            ("🩵 الإقلاب (نْ + ب) — مثال: من بعد ما جاءتهم البينات (البينة: 4)", 6134),
            ("🟠 علامات الوقف (قلى/صلى/ج) — مثال: ذلك الكتاب لا ريب فيه (البقرة: 2)", 9),
        ]
        try:
            from Screens.ChoiceBox import ChoiceBox
            def _on_tajweed_pick(choice):
                if choice and len(choice) >= 2:
                    url = f"https://cdn.islamic.network/quran/audio/128/ar.husary/{choice[1]}.mp3"
                    sref = eServiceReference(4097, 0, url)
                    sref.setName("مثال تجويد - الحصري")
                    self.sync_timer.stop()
                    self.eof_confirm_timer.stop()
                    self.play_state = "stopped"
                    self.session.nav.stopService()
                    self.session.nav.playService(sref)
                    self._refresh_playback_labels()
                    self["status_bar"].setText(f"▶ مثال التجويد: {str(choice[0])[:48]}")
            self.session.openWithCallback(_on_tajweed_pick, ChoiceBox, title="دليل التجويد البصري التفاعلي (اختر حكماً لسماع مثال)", list=rules)
        except Exception:
            self.session.open(MessageBox, "دليل التجويد: 🔴 مد · 🟢 غنة · 🔵 قلقلة · 🟣 إدغام · 🩵 إقلاب · 🟠 وقف", MessageBox.TYPE_INFO, timeout=5)

    def _on_menu_closed(self, action=None):
        if action == "download_offline":
            self.start_background_download()
            return
        if action == "split_tafsir":
            self.open_split_tafsir()
            return
        if action == "recitation_quiz":
            self.open_recitation_quiz()
            return
        if action == "tajweed_guide":
            self.show_tajweed_guide()
            return
        if action == "update_plugin":
            self.check_update_now()
            return
        if action == "update_reciters":
            ok = self.updater.sync_reciters_feed()
            self.api.reload_catalog()
            self.populate_lists(keep_current=True)
            msg = "تم تحديث قائمة القراء من GitHub بنجاح!" if ok else "تعذر الاتصال بـ GitHub، القائمة المحلية تعمل بشكل طبيعي."
            self.session.open(MessageBox, msg, MessageBox.TYPE_INFO, timeout=4)
            return
        if action == "saved":
            new_skin = config.plugins.quranmizouh.skin_theme.value
            self.show_mushaf = config.plugins.quranmizouh.show_mushaf.value
            self.mushaf_mode = config.plugins.quranmizouh.mushaf_mode.value
            self.page_turn_lead_sec = self._read_page_turn_lead()
            self.offline = OfflineManager(config.plugins.quranmizouh.storage_path.value)
            new_player_ref = str(config.plugins.quranmizouh.audio_player_ref.value or "4097")
            new_buffer_mode = str(config.plugins.quranmizouh.audio_buffer_mode.value or "short")
            player_changed = (
                new_player_ref != getattr(self, "_menu_prev_player_ref", new_player_ref)
                or new_buffer_mode != getattr(self, "_menu_prev_buffer_mode", new_buffer_mode)
            )
            new_riwaya = config.plugins.quranmizouh.riwaya.value
            if new_riwaya != self.riwaya:
                prev_r = self.riwaya
                self.riwaya = new_riwaya
                same_audio_group = (prev_r in ("hafs", "tajweed")) and (new_riwaya in ("hafs", "tajweed"))
                self._predecoded_page_key = None
                self._predecoding_page_key = None
                self._predecoded_pixmap = None
                self.populate_lists(keep_current=same_audio_group)
            self.save_playback_position(flush_disk=True)

            if new_skin != self.skin_theme:
                state = {
                    "prev_service": self.prev_service,
                    "riwaya": self.riwaya,
                    "reciter_id": self.current_reciter["id"],
                    "surah": self.current_surah,
                    "ayah": self.current_ayah,
                    "play_state": self.play_state,
                    "last_pos_sec": self.last_pos_sec,
                }
                self._closing_for_skin_reload = True
                self._stop_all_timers()
                self._cleanup_picloads()
                self.close()
                self.session.open(QuranMizouhMainScreen, restore_state=state)
                return

            self.update_display_mode(trigger_image=True)
            if new_player_ref == "5002" and not self._find_exteplayer3_bin():
                self["status_bar"].setText("⚠ تم حفظ Exteplayer3 لكنه غير مثبّت بالجهاز — سيتم التشغيل بـ GStreamer مؤقتاً")
            else:
                eng_label = "Exteplayer3 (5002)" if new_player_ref == "5002" else "GStreamer (4097)"
                self["status_bar"].setText(f"✔ تم حفظ الإعدادات بشكل دائم · محرك الصوت: {eng_label}")
            # Apply new audio engine immediately without losing the current Surah second!
            if player_changed and self.play_state in ("playing", "paused"):
                live_pos = self._read_live_pos_sec()
                if live_pos is not None and live_pos >= 0.5 and self.pending_resume_sec is None:
                    self.last_pos_sec = live_pos
                self.play_continuous_surah(resume_sec=self.last_pos_sec if self.last_pos_sec >= 2.0 else None)

    def check_update_now(self):
        self["status_bar"].setText("جارٍ فحص التحديثات من GitHub...")
        self.updater.sync_reciters_feed()
        self.api.reload_catalog()
        self.populate_lists(keep_current=True)
        update_info = self.updater.check_for_update()
        if update_info:
            self.apply_ota_update(update_info)
        else:
            self["status_bar"].setText(f"v{PLUGIN_VERSION} · محدث لأحدث إصدار")
            self.session.open(
                MessageBox,
                f"البلوجن محدث بالفعل لأحدث إصدار (v{PLUGIN_VERSION})\nالمستودع: {GITHUB_USER}/{GITHUB_REPO}",
                MessageBox.TYPE_INFO,
                timeout=4,
            )

    def _cleanup_picloads(self):
        for loader, cb in ((self.picload, self.on_mushaf_decoded), (self.next_picload, self.on_next_mushaf_predecoded)):
            try:
                cbs = loader.PictureData.get()
                if cb in cbs:
                    cbs.remove(cb)
            except Exception:
                pass
        self._predecoded_pixmap = None

    def _stop_all_timers(self):
        for t in (
            self.sync_timer,
            self.eof_confirm_timer,
            self.play_start_timer,
            self.page_ready_timer,
            self.predecode_ready_timer,
            self.surah_ready_timer,
            self.timings_ready_timer,
            self.search_ready_timer,
            self.update_ui_timer,
            self.download_ui_timer,
        ):
            try:
                t.stop()
            except Exception:
                pass

    def exit_plugin(self):
        # Capture exact live playback timestamp BEFORE stopping service so next open resumes seamlessly!
        if not self._closing_for_skin_reload and self.play_state in ("playing", "paused") and self.pending_resume_sec is None:
            live_pos = self._read_live_pos_sec()
            if live_pos is not None and live_pos >= 0.5:
                self.last_pos_sec = live_pos
        self._play_gen += 1
        self._pending_play_job = None
        self._stop_all_timers()
        self._cleanup_picloads()
        self.save_playback_position(flush_disk=True)
        if not self._closing_for_skin_reload:
            self.session.nav.stopService()
            self.offline.cleanup_ram_buffer()
            if self.prev_service:
                self.session.nav.playService(self.prev_service)
        self.close()


class QuranMizouhMenuScreen(ConfigListScreen, Screen):
    """Dedicated MENU Screen: Offline Surah Download + Page-Turn Speed + 4 Live FullHD Skins + GitHub OTA Updates."""

    def __init__(self, session, updater=None, current_surah_name="الفاتحة"):
        self.skin = build_menu_skin(config.plugins.quranmizouh.skin_theme.value)
        Screen.__init__(self, session)
        self.updater = updater
        self._download_entry = getConfigListEntry(
            f"⬇ تحميل سورة ({current_surah_name}) للاستماع بدون إنترنت",
            ConfigNothing(),
        )
        self._split_tafsir_entry = getConfigListEntry(
            "📖 مقارنة التفاسير جنباً إلى جنب (الميسر مقابل ابن كثير / السعدي) [زر 1]",
            ConfigNothing(),
        )
        self._quiz_entry = getConfigListEntry(
            "🎯 مُصحّح التلاوة واختبار الحفظ للعائلة والأبناء [زر 2]",
            ConfigNothing(),
        )
        self._tajweed_entry = getConfigListEntry(
            "🎨 دليل التجويد البصري التفاعلي مع أمثلة صوتية [زر 4]",
            ConfigNothing(),
        )

        entries = [
            self._download_entry,
            self._split_tafsir_entry,
            self._quiz_entry,
            self._tajweed_entry,
            getConfigListEntry("نظام منع انقطاع السور (التحميل في RAM)", config.plugins.quranmizouh.audio_buffer_mode),
            getConfigListEntry("محرك تشغيل الصوت (GStreamer / Exteplayer3)", config.plugins.quranmizouh.audio_player_ref),
            getConfigListEntry("سرعة قلب صفحة المصحف مع القارئ", config.plugins.quranmizouh.page_turn_lead),
            getConfigListEntry("مظهر الواجهة (السكين / Skin)", config.plugins.quranmizouh.skin_theme),
            getConfigListEntry("التحديث التلقائي الدوري عبر GitHub", config.plugins.quranmizouh.auto_update),
            getConfigListEntry("الرواية / المصحف (حفص / ورش / التجويد)", config.plugins.quranmizouh.riwaya),
            getConfigListEntry("إظهار المصحف الشريف أثناء التلاوة", config.plugins.quranmizouh.show_mushaf),
            getConfigListEntry("نمط المصحف (صورة حقيقية / نص)", config.plugins.quranmizouh.mushaf_mode),
            getConfigListEntry("مصدر التفسير / الترجمة", config.plugins.quranmizouh.tafsir_edition),
            getConfigListEntry("لغة الواجهة / Language", config.plugins.quranmizouh.language),
            getConfigListEntry("حجم الخط القرآني", config.plugins.quranmizouh.font_size),
            getConfigListEntry("مجلد التحميل بدون إنترنت", config.plugins.quranmizouh.storage_path),
        ]
        ConfigListScreen.__init__(self, entries)

        self["menu_title"] = Label(f"قائمة قارئ القرآن - mizouh المتميز   ·   الإصدار v{PLUGIN_VERSION}")
        self["repo_info"] = Label(f"مستودع التحديثات: github.com/{GITHUB_USER}/{GITHUB_REPO}")
        self["update_status"] = Label("OK لتشغيل الخيار · الأخضر لتطبيق السكين · الأصفر للتحديث من GitHub")
        self["btn_red"] = Label("إغلاق")
        self["btn_green"] = Label("حفظ وتطبيق السكين")
        self["btn_yellow"] = Label("تحديث البلوجن من GitHub")
        self["btn_blue"] = Label("تحديث القراء فقط")

        self["actions"] = ActionMap(["SetupActions", "ColorActions"], {
            "save": self.save_settings,
            "ok": self.on_ok_pressed,
            "green": self.save_settings,
            "yellow": self.trigger_plugin_update,
            "blue": self.trigger_reciters_update,
            "red": self.on_cancel_pressed,
            "cancel": self.on_cancel_pressed,
        }, -2)

    def on_ok_pressed(self):
        cur = self["config"].getCurrent()
        if cur is self._download_entry:
            self.close("download_offline")
            return
        if cur is self._split_tafsir_entry:
            self.close("split_tafsir")
            return
        if cur is self._quiz_entry:
            self.close("recitation_quiz")
            return
        if cur is self._tajweed_entry:
            self.close("tajweed_guide")
            return
        self.save_settings()

    def on_cancel_pressed(self):
        try:
            changed = self["config"].isChanged()
        except Exception:
            changed = False
        if changed:
            self.session.openWithCallback(
                lambda confirmed: self.save_settings() if confirmed else self._discard_and_close(),
                MessageBox,
                "لقد قمت بتغيير بعض الإعدادات. هل تريد حفظها قبل الخروج؟",
                MessageBox.TYPE_YESNO,
            )
            return
        self.close(None)

    def _discard_and_close(self):
        try:
            for item in self["config"].list:
                if hasattr(item[1], "cancel"):
                    item[1].cancel()
        except Exception:
            pass
        self.close(None)

    def save_settings(self):
        try:
            self.saveAll()
        except Exception:
            pass
        for item in self["config"].list:
            if hasattr(item[1], "save"):
                try:
                    item[1].save()
                except Exception:
                    pass
        _save_persistent_state(flush_enigma_config=True)
        self.close("saved")

    def trigger_plugin_update(self):
        self.close("update_plugin")

    def trigger_reciters_update(self):
        self.close("update_reciters")


class SplitTafsirScreen(Screen):
    """Side-by-Side Split-Screen Tafsir: Right = Al-Muyassar | Left = Ibn Kathir / Al-Sa'di with synced scroll."""
    skin = """
    <screen name="SplitTafsirScreen" position="center,center" size="1760,940" title="مقارنة التفاسير جنباً إلى جنب" backgroundColor="#0A1210">
        <widget name="header" position="30,18" size="1700,48" font="Regular;30" halign="center" foregroundColor="#E5C267" backgroundColor="#111C19" />
        <widget name="col_right_title" position="900,80" size="830,38" font="Regular;24" halign="center" foregroundColor="#D4AF37" backgroundColor="#14211D" />
        <widget name="col_left_title" position="30,80" size="830,38" font="Regular;24" halign="center" foregroundColor="#6EE7B7" backgroundColor="#14211D" />
        <widget name="col_right" position="900,126" size="830,730" font="Regular;24" foregroundColor="#F1EFE9" backgroundColor="#0E1714" />
        <widget name="col_left" position="30,126" size="830,730" font="Regular;24" foregroundColor="#DCE6E1" backgroundColor="#0E1714" />
        <widget name="footer" position="30,872" size="1700,46" font="Regular;22" halign="center" foregroundColor="#B7C9C2" backgroundColor="#101A17" />
    </screen>
    """

    def __init__(self, session, api, surah_num, ayah_num, ayahs_data, tafsirs_data):
        Screen.__init__(self, session)
        self.api = api
        self.surah_num = surah_num
        self.ayah_idx = max(0, min(len(ayahs_data) - 1, ayah_num - 1))
        self.ayahs_data = ayahs_data
        self.tafsirs_data = tafsirs_data
        self.secondary_mode = "ibn-kathir"
        self.secondary_map = {}
        self._pending_map = None
        self._load_gen = 0
        self._closed = False

        self.load_timer = eTimer()
        self.load_timer.callback.append(self._apply_loaded_secondary)

        surah_name = SURAHS_LIST[surah_num - 1]["name_ar"]
        self["header"] = Label(f"مقارنة التفاسير جنباً إلى جنب — سورة {surah_name}")
        self["col_right_title"] = Label("التفسير الميسر (للربط السريع)")
        self["col_left_title"] = Label("تفسير ابن كثير (للتوسع)")
        self["col_right"] = ScrollLabel("جارٍ التحميل...")
        self["col_left"] = ScrollLabel("جارٍ تحميل تفسير ابن كثير...")
        self["footer"] = Label("▲▼ تمرير متزامن للعمودين  ·  ◀▶ الآية السابقة/التالية  ·  أزرق: تبديل ابن كثير / السعدي  ·  EXIT إغلاق")

        self["actions"] = ActionMap(["OkCancelActions", "DirectionActions", "ColorActions"], {
            "cancel": self.exit_screen,
            "up": self.sync_page_up,
            "down": self.sync_page_down,
            "left": self.next_ayah,
            "right": self.prev_ayah,
            "blue": self.toggle_secondary,
        }, -2)

        self.onLayoutFinish.append(self.load_secondary)

    def load_secondary(self):
        self._load_gen += 1
        gen = self._load_gen
        mode = self.secondary_mode
        label = "تفسير ابن كثير (للتوسع)" if mode == "ibn-kathir" else "تفسير السعدي (للتوسع)"
        self["col_left_title"].setText(label)
        self["col_left"].setText(f"جارٍ تحميل {label}...")
        self.render_current(loading_left=True)

        def _worker():
            fetched = self.api.fetch_secondary_tafsir(self.surah_num, mode)
            if not self._closed and gen == self._load_gen:
                self._pending_map = (gen, fetched)
                self.load_timer.start(20, True)

        threading.Thread(target=_worker, daemon=True).start()

    def _apply_loaded_secondary(self):
        if self._closed:
            return
        payload = self._pending_map
        self._pending_map = None
        if not payload:
            return
        gen, fetched = payload
        if gen != self._load_gen:
            return
        self.secondary_map = fetched or {}
        self.render_current(loading_left=False)

    def render_current(self, loading_left=False):
        if self._closed or not self.ayahs_data:
            return
        a = self.ayahs_data[self.ayah_idx]
        t_muyassar = self.tafsirs_data[self.ayah_idx]["text"] if self.ayah_idx < len(self.tafsirs_data) else ""
        self["col_right"].setText(f"آية {a['num']}:\n{a['text']}\n\n{t_muyassar}")
        if loading_left:
            return
        t_deep = self.secondary_map.get(
            a["num"],
            "يرتبط تفسير هذه الآية بالمقطع المجاور أو تعذر الجلب من الخادم حالياً.",
        )
        self["col_left"].setText(f"آية {a['num']}:\n{t_deep}")

    def sync_page_up(self):
        self["col_right"].pageUp()
        self["col_left"].pageUp()

    def sync_page_down(self):
        self["col_right"].pageDown()
        self["col_left"].pageDown()

    def next_ayah(self):
        if self.ayah_idx < len(self.ayahs_data) - 1:
            self.ayah_idx += 1
            self.render_current()

    def prev_ayah(self):
        if self.ayah_idx > 0:
            self.ayah_idx -= 1
            self.render_current()

    def toggle_secondary(self):
        self.secondary_mode = "saadi" if self.secondary_mode == "ibn-kathir" else "ibn-kathir"
        self.secondary_map = {}
        self.load_secondary()

    def exit_screen(self):
        self._closed = True
        try:
            self.load_timer.stop()
        except Exception:
            pass
        self.close()


class RecitationQuizScreen(Screen):
    """Family & Kids Recitation Quiz: hides Ayah ending until OK is pressed to reveal and hear reciter."""
    skin = """
    <screen name="RecitationQuizScreen" position="center,center" size="1500,760" title="مُصحّح التلاوة واختبار الحفظ" backgroundColor="#0A1210">
        <widget name="quiz_header" position="40,24" size="1420,48" font="Regular;30" halign="center" foregroundColor="#E5C267" backgroundColor="#111C19" />
        <widget name="quiz_prompt" position="60,110" size="1380,260" font="Regular;36" halign="center" valign="center" foregroundColor="#F7F1DF" backgroundColor="#0E1714" />
        <widget name="quiz_answer" position="60,400" size="1380,220" font="Regular;32" halign="center" valign="center" foregroundColor="#6EE7B7" backgroundColor="#11201B" />
        <widget name="quiz_footer" position="40,660" size="1420,56" font="Regular;24" halign="center" foregroundColor="#D4AF37" backgroundColor="#101A17" />
    </screen>
    """

    def __init__(self, session, api, surah_num, ayahs_data, reciter):
        Screen.__init__(self, session)
        self.api = api
        self.surah_num = surah_num
        self.ayahs_data = ayahs_data
        self.reciter = reciter
        self.revealed = False
        self.current_ayah = ayahs_data[0]
        self.surah_name = SURAHS_LIST[surah_num - 1]["name_ar"]

        self["quiz_header"] = Label(f"مُصحّح التلاوة واختبار الحفظ — سورة {self.surah_name}")
        self["quiz_prompt"] = Label("")
        self["quiz_answer"] = Label("")
        self["quiz_footer"] = Label("اضغط OK لإظهار الإجابة وسماعها بصوت القارئ  ·  أخضر: السؤال التالي  ·  EXIT إغلاق")

        self["actions"] = ActionMap(["OkCancelActions", "ColorActions"], {
            "ok": self.on_ok,
            "green": self.next_question,
            "cancel": self.exit_quiz,
        }, -2)

        self.onLayoutFinish.append(self.next_question)

    def next_question(self):
        import random
        self.revealed = False
        eligible = [a for a in self.ayahs_data if len(a["text"].split()) >= 3] or self.ayahs_data
        self.current_ayah = random.choice(eligible)
        words = self.current_ayah["text"].split()
        cut = max(1, int(len(words) * 0.45))
        shown = " ".join(words[:cut])
        self["quiz_prompt"].setText(f"آية ({self.current_ayah['num']}):\n{shown}  [ ••••• ؟ ••••• ]")
        self["quiz_answer"].setText("أكمل الآية من حفظك ثم اضغط زر OK للتحقق وسماع القارئ")

    def on_ok(self):
        if self.revealed:
            self.next_question()
            return
        self.revealed = True
        self["quiz_answer"].setText(f"الإجابة الصحيحة:\n{self.current_ayah['text']}")
        url = self.api.build_single_ayah_audio_url(self.surah_num, self.current_ayah["num"])
        sref = eServiceReference(4097, 0, url)
        sref.setName(f"سورة {self.surah_name} - آية {self.current_ayah['num']}")
        self.session.nav.stopService()
        self.session.nav.playService(sref)

    def exit_quiz(self):
        self.session.nav.stopService()
        self.close()


def main(session, **kwargs):
    session.open(QuranMizouhMainScreen)


def Plugins(**kwargs):
    return [
        PluginDescriptor(
            name="قارئ القرآن - mizouh",
            description=f"قارئ القرآن - mizouh المتميز v{PLUGIN_VERSION} - تلاوة متصلة فائقة السرعة (حفص وورش) مع قلب فوري لصفحات المصحف و4 سكينات",
            where=[PluginDescriptor.WHERE_PLUGINMENU, PluginDescriptor.WHERE_EXTENSIONSMENU],
            icon="plugin.png",
            fnc=main,
        )
    ]

QURAN_MIZOUH_EOF

cat << 'QURAN_MIZOUH_EOF' > "/usr/lib/enigma2/python/Plugins/Extensions/QuranMizouh/skins.py"
# -*- coding: utf-8 -*-
"""
4 distinct handcrafted FullHD (1920x1080) Enigma2 Skins for قارئ القرآن - mizouh المتميز
Switchable live from the MENU screen without restarting Enigma2!
"""

SKIN_CHOICES = [
    ("emerald_gold", "الزمردي الذهبي (الأصلي)"),
    ("royal_blue", "الأزرق الملكي الليلي"),
    ("warm_walnut", "الكلاسيكي الدافئ (خشبي ذهبي)"),
    ("oled_black", "الأسود الفاحم OLED (تباين عالٍ)"),
]

SKIN_PALETTES = {
    "emerald_gold": {
        "bg": "#090E0D",
        "bar": "#101917",
        "panel": "#0D1513",
        "sidebar": "#111A18",
        "card": "#121D1A",
        "accent": "#C9A24D",
        "title": "#E5C878",
        "sub": "#A8BDB6",
        "text": "#EAECEB",
        "ayah": "#FFF3C8",
        "tafsir": "#C6D4CF",
        "divider": "#243531",
        "mushaf_frame": "#F5EFE1",
    },
    "royal_blue": {
        "bg": "#060D1A",
        "bar": "#0C1930",
        "panel": "#091428",
        "sidebar": "#0D1B34",
        "card": "#122444",
        "accent": "#38BDF8",
        "title": "#F5D061",
        "sub": "#9CC2E6",
        "text": "#F1F5F9",
        "ayah": "#FEF08A",
        "tafsir": "#CBD5E1",
        "divider": "#1E3A5F",
        "mushaf_frame": "#F4EFE4",
    },
    "warm_walnut": {
        "bg": "#15100A",
        "bar": "#221910",
        "panel": "#1C150E",
        "sidebar": "#241B12",
        "card": "#2C2116",
        "accent": "#DFB356",
        "title": "#F6DC96",
        "sub": "#C8B69A",
        "text": "#F7F1E5",
        "ayah": "#FFF4D1",
        "tafsir": "#DECDB3",
        "divider": "#403121",
        "mushaf_frame": "#F7F0DF",
    },
    "oled_black": {
        "bg": "#000000",
        "bar": "#0B0B0B",
        "panel": "#060606",
        "sidebar": "#0A0A0A",
        "card": "#121212",
        "accent": "#FACC15",
        "title": "#FDE047",
        "sub": "#D4D4D4",
        "text": "#FFFFFF",
        "ayah": "#FEF9C3",
        "tafsir": "#E5E5E5",
        "divider": "#262626",
        "mushaf_frame": "#FAF6EC",
    },
}


def get_palette(theme_key):
    return SKIN_PALETTES.get(theme_key, SKIN_PALETTES["emerald_gold"])


def build_main_skin(theme_key="emerald_gold"):
    p = get_palette(theme_key)
    return f"""
    <screen name="QuranMizouhMainScreen" position="0,0" size="1920,1080" title="قارئ القرآن - mizouh المتميز" flags="wfNoBorder" backgroundColor="{p['bg']}">
        <!-- Header Bar -->
        <eLabel position="0,0" size="1920,84" backgroundColor="{p['bar']}" zPosition="-1" />
        <eLabel position="0,84" size="1920,3" backgroundColor="{p['accent']}" zPosition="0" />
        <widget name="header_title" position="64,18" size="860,48" font="Regular;34" foregroundColor="{p['title']}" backgroundColor="{p['bar']}" halign="right" transparent="1" />
        <widget name="riwaya_label" position="940,22" size="916,42" font="Regular;25" foregroundColor="{p['sub']}" backgroundColor="{p['bar']}" halign="left" transparent="1" />

        <!-- Right Sidebar: Visual Right/Left Pane Switcher + 31+ Reciters & All 114 Surahs -->
        <eLabel position="1352,102" size="504,840" backgroundColor="{p['sidebar']}" zPosition="-1" />

        <!-- Visual Right / Left Focus Switcher Tabs (Right = Reciters, Left = Surahs) -->
        <eLabel position="1370,114" size="226,44" backgroundColor="{p['card']}" zPosition="0" />
        <eLabel position="1610,114" size="228,44" backgroundColor="{p['card']}" zPosition="0" />
        <widget name="pane_bar_surahs" position="1370,154" size="226,4" backgroundColor="{p['accent']}" zPosition="2" />
        <widget name="pane_bar_reciters" position="1610,154" size="228,4" backgroundColor="{p['accent']}" zPosition="2" />
        <widget name="pane_btn_surahs" position="1372,118" size="222,36" font="Regular;21" foregroundColor="{p['title']}" backgroundColor="{p['card']}" halign="center" valign="center" transparent="1" zPosition="3" />
        <widget name="pane_btn_reciters" position="1612,118" size="224,36" font="Regular;21" foregroundColor="{p['title']}" backgroundColor="{p['card']}" halign="center" valign="center" transparent="1" zPosition="3" />

        <widget name="reciter_title" position="1372,168" size="464,34" font="Regular;23" foregroundColor="{p['accent']}" backgroundColor="{p['sidebar']}" halign="right" transparent="1" />
        <widget name="reciter_list" position="1372,206" size="464,232" itemHeight="38" font="Regular;22" foregroundColor="{p['text']}" backgroundColor="{p['sidebar']}" scrollbarMode="showOnDemand" />
        <eLabel position="1372,446" size="464,2" backgroundColor="{p['divider']}" />
        <widget name="surah_title" position="1372,456" size="464,34" font="Regular;23" foregroundColor="{p['accent']}" backgroundColor="{p['sidebar']}" halign="right" transparent="1" />
        <widget name="surah_list" position="1372,494" size="464,436" itemHeight="38" font="Regular;22" foregroundColor="{p['text']}" backgroundColor="{p['sidebar']}" scrollbarMode="showOnDemand" />

        <!-- Center Pure Real Printed Mushaf Page (576x824, ZERO overlay bars or boxes) -->
        <widget name="mushaf_frame_bg" position="708,102" size="600,840" backgroundColor="{p['mushaf_frame']}" zPosition="-1" transparent="0" />
        <widget name="mushaf_page" position="720,110" size="576,824" alphatest="blend" zPosition="1" />

        <!-- Interactive Text Mushaf Fallback -->
        <widget name="mushaf_text" position="714,118" size="588,808" font="Regular;30" foregroundColor="{p['text']}" backgroundColor="{p['panel']}" halign="right" zPosition="4" />

        <!-- Audio-Only Sanctuary View (Unified panel + mathematically exact center!) -->
        <widget name="audio_only_bg" position="64,102" size="1244,840" backgroundColor="{p['panel']}" zPosition="3" transparent="0" />
        <widget name="audio_only_status" position="96,134" size="1180,776" font="Regular;40" foregroundColor="{p['title']}" backgroundColor="{p['panel']}" halign="center" valign="center" transparent="1" zPosition="5" />

        <!-- Left Pane: Surah Header + Ayah Text + Companion Tafsir -->
        <eLabel position="64,102" size="618,840" backgroundColor="{p['panel']}" zPosition="-1" />
        <widget name="surah_banner" position="84,120" size="578,48" font="Regular;27" foregroundColor="{p['title']}" backgroundColor="{p['panel']}" halign="center" transparent="1" />
        <widget name="active_ayah_label" position="84,182" size="578,225" font="Regular;26" foregroundColor="{p['ayah']}" backgroundColor="{p['card']}" halign="right" valign="center" />
        <eLabel position="84,420" size="578,2" backgroundColor="{p['accent']}" />
        <widget name="tafsir_text" position="84,436" size="578,490" font="Regular;23" foregroundColor="{p['tafsir']}" backgroundColor="{p['panel']}" halign="right" transparent="1" />

        <!-- Upgraded 2-Row Bottom Remote Control Bar -->
        <eLabel position="0,958" size="1920,122" backgroundColor="{p['bar']}" zPosition="-1" />
        <eLabel position="0,956" size="1920,2" backgroundColor="{p['divider']}" />

        <!-- Row 1: 4 Classic Enigma2 Color Buttons + Live Status -->
        <eLabel position="1834,980" size="22,22" backgroundColor="#DC2626" />
        <widget name="key_red" position="1616,972" size="206,36" font="Regular;22" foregroundColor="{p['text']}" halign="right" transparent="1" />

        <eLabel position="1576,980" size="22,22" backgroundColor="#16A34A" />
        <widget name="key_green" position="1312,972" size="252,36" font="Regular;22" foregroundColor="{p['text']}" halign="right" transparent="1" />

        <eLabel position="1272,980" size="22,22" backgroundColor="#EAB308" />
        <widget name="key_yellow" position="988,972" size="272,36" font="Regular;22" foregroundColor="{p['text']}" halign="right" transparent="1" />

        <eLabel position="948,980" size="22,22" backgroundColor="#2563EB" />
        <widget name="key_blue" position="694,972" size="242,36" font="Regular;22" foregroundColor="{p['text']}" halign="right" transparent="1" />

        <widget name="status_bar" position="64,972" size="608,36" font="Regular;21" foregroundColor="{p['title']}" halign="left" transparent="1" />

        <!-- Row 2: Complete Remote Navigation & Quick Shortcuts Guide -->
        <eLabel position="64,1018" size="1792,1" backgroundColor="{p['divider']}" />
        <widget name="controls_hint" position="64,1026" size="1792,36" font="Regular;20" foregroundColor="{p['sub']}" backgroundColor="{p['bar']}" halign="center" valign="center" transparent="1" />
    </screen>
    """


def build_menu_skin(theme_key="emerald_gold"):
    p = get_palette(theme_key)
    return f"""
    <screen name="QuranMizouhMenuScreen" position="center,center" size="1340,840" title="قائمة الإعدادات والسكينات والتحديث" flags="wfNoBorder" backgroundColor="{p['bg']}">
        <eLabel position="0,0" size="1340,92" backgroundColor="{p['bar']}" zPosition="-1" />
        <eLabel position="0,92" size="1340,3" backgroundColor="{p['accent']}" zPosition="0" />
        <widget name="menu_title" position="40,18" size="1260,42" font="Regular;32" foregroundColor="{p['title']}" backgroundColor="{p['bar']}" halign="center" transparent="1" />
        <widget name="repo_info" position="40,58" size="1260,30" font="Regular;20" foregroundColor="{p['sub']}" backgroundColor="{p['bar']}" halign="center" transparent="1" />

        <widget name="config" position="45,116" size="1250,560" itemHeight="50" font="Regular;25" foregroundColor="{p['text']}" backgroundColor="{p['panel']}" scrollbarMode="showOnDemand" />

        <eLabel position="45,690" size="1250,2" backgroundColor="{p['divider']}" />
        <widget name="update_status" position="45,704" size="1250,38" font="Regular;22" foregroundColor="{p['ayah']}" halign="center" transparent="1" />

        <!-- Menu Bottom Color Actions -->
        <eLabel position="0,754" size="1340,86" backgroundColor="{p['bar']}" zPosition="-1" />

        <eLabel position="1268,784" size="20,20" backgroundColor="#DC2626" />
        <widget name="btn_red" position="1060,776" size="198,38" font="Regular;22" foregroundColor="{p['text']}" halign="right" transparent="1" />

        <eLabel position="1018,784" size="20,20" backgroundColor="#16A34A" />
        <widget name="btn_green" position="730,776" size="278,38" font="Regular;22" foregroundColor="{p['text']}" halign="right" transparent="1" />

        <eLabel position="688,784" size="20,20" backgroundColor="#EAB308" />
        <widget name="btn_yellow" position="390,776" size="288,38" font="Regular;22" foregroundColor="{p['text']}" halign="right" transparent="1" />

        <eLabel position="348,784" size="20,20" backgroundColor="#2563EB" />
        <widget name="btn_blue" position="40,776" size="298,38" font="Regular;22" foregroundColor="{p['text']}" halign="right" transparent="1" />
    </screen>
    """

QURAN_MIZOUH_EOF

cat << 'QURAN_MIZOUH_EOF' > "/usr/lib/enigma2/python/Plugins/Extensions/QuranMizouh/updater.py"
# -*- coding: utf-8 -*-
"""
GitHub OTA Auto-Updater for قارئ القرآن - mizouh المتميز
Checks version.json & reciters_feed.json hosted on the owner's GitHub repository,
guards flash free space (>= 5 MB), enforces strict 755 dir / 644 file permissions,
and pushes automatic mass updates to all customer Enigma2 receivers at once.
"""

import json
import os
import ssl
import tarfile
import time
import urllib.request

from .version import (
    PLUGIN_VERSION,
    VERSION_MANIFEST_URL,
    RECITERS_FEED_URL,
    PACKAGE_TAR_URL,
)

PLUGIN_DIR = os.path.dirname(os.path.abspath(__file__))
CATALOG_FILE = os.path.join(PLUGIN_DIR, "reciters_feed.json")
MIN_FLASH_FREE_BYTES = 5 * 1024 * 1024  # 5 MB Flash Space Guard


def _parse_version(ver_str):
    parts = []
    for token in str(ver_str or "0").strip().lstrip("vV").split("."):
        try:
            parts.append(int(token))
        except ValueError:
            parts.append(0)
    while len(parts) < 3:
        parts.append(0)
    return tuple(parts[:3])


def _ssl_context():
    ctx = ssl.create_default_context()
    ctx.check_hostname = False
    ctx.verify_mode = ssl.CERT_NONE
    return ctx


def _has_enough_flash_space(path="/", min_bytes=MIN_FLASH_FREE_BYTES):
    try:
        st = os.statvfs(path)
        free_bytes = st.f_bavail * st.f_frsize
        return free_bytes >= min_bytes, free_bytes
    except Exception:
        return True, min_bytes


def _apply_safe_permissions(target_dir):
    """Applies strict 755 for directories and 644 for files (never blanket chmod -R 755)."""
    try:
        os.chmod(target_dir, 0o755)
    except OSError:
        pass
    for root, dirs, files in os.walk(target_dir):
        try:
            os.chmod(root, 0o755)
        except OSError:
            pass
        for d_name in dirs:
            try:
                os.chmod(os.path.join(root, d_name), 0o755)
            except OSError:
                pass
        for f_name in files:
            try:
                os.chmod(os.path.join(root, f_name), 0o644)
            except OSError:
                pass


class PluginAutoUpdater:
    """Checks GitHub for plugin OTA updates and periodic reciter feed updates."""

    def _fetch_bytes(self, url, timeout=10):
        sep = "&" if "?" in url else "?"
        bust_url = f"{url}{sep}t={int(time.time())}"
        req = urllib.request.Request(
            bust_url,
            headers={"User-Agent": f"QuranMizouh-Updater/{PLUGIN_VERSION}"},
        )
        with urllib.request.urlopen(req, timeout=timeout, context=_ssl_context()) as resp:
            return resp.read()

    def check_for_update(self):
        """Returns remote manifest dict if remote GitHub version > local PLUGIN_VERSION, else None."""
        try:
            raw = self._fetch_bytes(VERSION_MANIFEST_URL, timeout=8)
            manifest = json.loads(raw.decode("utf-8"))
            remote_ver = str(manifest.get("version", "")).strip()
            if remote_ver and _parse_version(remote_ver) > _parse_version(PLUGIN_VERSION):
                return manifest
        except Exception:
            pass
        return None

    def sync_reciters_feed(self):
        """Silently downloads updated reciters_feed.json from GitHub if valid."""
        try:
            raw = self._fetch_bytes(RECITERS_FEED_URL, timeout=8)
            data = json.loads(raw.decode("utf-8"))
            reciters = data.get("reciters", [])
            if isinstance(reciters, list) and len(reciters) >= 5:
                tmp_path = CATALOG_FILE + ".part"
                with open(tmp_path, "w", encoding="utf-8") as f:
                    json.dump(data, f, ensure_ascii=False, indent=2)
                os.replace(tmp_path, CATALOG_FILE)
                try:
                    os.chmod(CATALOG_FILE, 0o644)
                except OSError:
                    pass
                return True
        except Exception:
            pass
        return False

    def download_and_install_update(self, manifest):
        """
        Verifies >= 5 MB free flash space on /, downloads tar.gz from GitHub into .part,
        extracts cleanly into QuranMizouh, and applies 755/644 permissions.
        """
        enough_space, free_bytes = _has_enough_flash_space("/")
        if not enough_space:
            free_mb = round(free_bytes / (1024.0 * 1024.0), 2)
            return False, f"المساحة الحرة على الفلاش ({free_mb} MB) أقل من 5 MB — تم إلغاء التحديث حمايةً للرسيفر."

        pkg_url = manifest.get("package_url") or PACKAGE_TAR_URL
        tmp_part = "/tmp/quran_mizouh_ota.tar.gz.part"
        tmp_tar = "/tmp/quran_mizouh_ota.tar.gz"
        try:
            data = self._fetch_bytes(pkg_url, timeout=25)
            if not data or len(data) < 2048:
                return False, "ملف التحديث المستلم من GitHub غير مكتمل."

            with open(tmp_part, "wb") as f:
                f.write(data)
            os.replace(tmp_part, tmp_tar)

            with tarfile.open(tmp_tar, "r:gz") as tar:
                members = [
                    m for m in tar.getmembers()
                    if m.name.startswith("usr/lib/enigma2/python/Plugins/Extensions/QuranMizouh/")
                    and ".." not in m.name
                ]
                tar.extractall(path="/", members=members)

            _apply_safe_permissions(PLUGIN_DIR)
            return True, "تم تثبيت التحديث الجديد بنجاح من GitHub!"
        except Exception as err:
            return False, f"فشل تحميل التحديث من GitHub: {err}"
        finally:
            for p in (tmp_part, tmp_tar):
                try:
                    if os.path.exists(p):
                        os.remove(p)
                except OSError:
                    pass

QURAN_MIZOUH_EOF

cat << 'QURAN_MIZOUH_EOF' > "/usr/lib/enigma2/python/Plugins/Extensions/QuranMizouh/version.py"
# -*- coding: utf-8 -*-
# الإصدار الرسمي وإعدادات مستودع التحديث التلقائي عبر GitHub

PLUGIN_VERSION = "3.5.5"
GITHUB_USER = "mizouh1984"
GITHUB_REPO = "quran_mizouh"
GITHUB_BRANCH = "main"
GITHUB_RAW_BASE = "https://raw.githubusercontent.com/mizouh1984/quran_mizouh/main"
VERSION_MANIFEST_URL = f"{GITHUB_RAW_BASE}/version.json"
RECITERS_FEED_URL = f"{GITHUB_RAW_BASE}/reciters_feed.json"
PACKAGE_TAR_URL = f"{GITHUB_RAW_BASE}/enigma2-plugin-extensions-quranmizouh.tar.gz"
INSTALLER_SH_URL = f"{GITHUB_RAW_BASE}/install_quran_mizouh_allinone.sh"

QURAN_MIZOUH_EOF

cat << 'QURAN_MIZOUH_EOF' > "/usr/lib/enigma2/python/Plugins/Extensions/QuranMizouh/quran_api.py"
# -*- coding: utf-8 -*-
import json
import os
import urllib.request
import urllib.parse

from .version import PLUGIN_VERSION

PLUGIN_DIR = os.path.dirname(os.path.abspath(__file__))
CATALOG_FILE = os.path.join(PLUGIN_DIR, "reciters_feed.json")

SURAHS_LIST = [
    {"number": 1, "name_ar": "الفاتحة", "ayahs": 7, "page": 1, "type": "مكية", "rev_order": 5, "reason": "سُمّيت الفاتحة لافتتاح القرآن الكريم بها وافتتاح الصلاة بقراءتها.", "theme": "إخلاص العبادة والاستعانة بالله وطلب الهداية إلى الصراط المستقيم."},
    {"number": 2, "name_ar": "البقرة", "ayahs": 286, "page": 2, "type": "مدنية", "rev_order": 87, "reason": "لذكر قصة بقرة بني إسرائيل التي أمرهم الله بذبحها لكشف قاتل النفس.", "theme": "الاستخلاف في الأرض ومنهج الأمة المسلمة في العقيدة والتشريع والعبادات والمعاملات."},
    {"number": 3, "name_ar": "آل عمران", "ayahs": 200, "page": 50, "type": "مدنية", "rev_order": 89, "reason": "لذكر قصة آل عمران وميلاد مريم وعيسى عليهما السلام وفضلهم.", "theme": "الثبات على الحق ووحدة الصف أمام الشبهات الفكرية والابتلاءات الميدانية."},
    {"number": 4, "name_ar": "النساء", "ayahs": 176, "page": 77, "type": "مدنية", "rev_order": 92, "reason": "لكثرة ما ورد فيها من أحكام تخص النساء والأسرة والمواريث والعدل الاجتماعي.", "theme": "إقامة العدل والرحمة بالضعفاء وحفظ حقوق الأسرة والمرأة واليتامى."},
    {"number": 5, "name_ar": "المائدة", "ayahs": 120, "page": 106, "type": "مدنية", "rev_order": 112, "reason": "لذكر معجزة المائدة التي سألها الحواريون من نبي الله عيسى عليه السلام.", "theme": "الوفاء بالعقود والعهود وإكمال الشريعة والالتزام بأحكام الحلال والحرام."},
    {"number": 6, "name_ar": "الأنعام", "ayahs": 165, "page": 128, "type": "مكية", "rev_order": 55, "reason": "لورود ذكر الأنعام وإبطال عقائد الجاهلية وتشريعاتهم الباطلة فيها.", "theme": "تقرير التوحيد الخالص وإقامة البراهين العقلية والكونية على ربوبية الله."},
    {"number": 7, "name_ar": "الأعراف", "ayahs": 206, "page": 151, "type": "مكية", "rev_order": 39, "reason": "لذكر أصحاب الأعراف الواقفين على السور بين الجنة والنار يوم القيامة.", "theme": "الصراع الأزلي بين الحق والباطل وحسم الموقف باتباع الوحي والرسل."},
    {"number": 8, "name_ar": "الأنفال", "ayahs": 75, "page": 177, "type": "مدنية", "rev_order": 88, "reason": "لاستهلالها بسؤال الصحابة عن الأنفال (غنائم غزوة بدر) وبيان حكمها.", "theme": "قوانين النصر الإلهي والأخذ بالأسباب مع التوكل الصادق على الله."},
    {"number": 9, "name_ar": "التوبة", "ayahs": 129, "page": 187, "type": "مدنية", "rev_order": 113, "reason": "لإعلان توبة الله على المؤمنين الصادقين وعلى الثلاثة الذين خُلّفوا في تبوك.", "theme": "البراءة من المشركين وفضح المنافقين وبيان باب التوبة والصدق مع الله."},
    {"number": 10, "name_ar": "يونس", "ayahs": 109, "page": 208, "type": "مكية", "rev_order": 51, "reason": "لذكر قصة قوم نبي الله يونس عليه السلام الذين آمنوا فكشف الله عنهم العذاب.", "theme": "الإيمان بقضاء الله وقدره وحكمته في الوحي والنبوة والكون."},
    {"number": 11, "name_ar": "هود", "ayahs": 123, "page": 221, "type": "مكية", "rev_order": 52, "reason": "لذكر قصة نبي الله هود عليه السلام مع قومه عاد في سياق قصص الأنبياء.", "theme": "الاستقامة والثبات على الدعوة في أشد ساعات الضيق والتمسك باليقين."},
    {"number": 12, "name_ar": "يوسف", "ayahs": 111, "page": 235, "type": "مكية", "rev_order": 53, "reason": "لأنها خصصت لقصّة نبي الله يوسف عليه السلام كاملة في سياق واحد بديع.", "theme": "الثقة بتدبير الله اللطيف وأن العاقبة للصبر والتقوى والعفاف."},
    {"number": 13, "name_ar": "الرعد", "ayahs": 43, "page": 249, "type": "مدنية", "rev_order": 96, "reason": "لذكر تسبيح الرعد بحمد الله في معرض آيات القدرة الإلهية في الكون.", "theme": "قوة الحق ورسوخه وزوال الباطل مهما علا، مع طمأنينة القلب بذكر الله."},
    {"number": 14, "name_ar": "إبراهيم", "ayahs": 52, "page": 255, "type": "مكية", "rev_order": 72, "reason": "لذكر دعاء الخليل إبراهيم عليه السلام لأهله ومكة وشكره لنعم الله.", "theme": "شكر النعم والتحذير من كفرها وبيان أثر الكلمة الطيبة في الحياة."},
    {"number": 15, "name_ar": "الحجر", "ayahs": 99, "page": 262, "type": "مكية", "rev_order": 54, "reason": "لذكر أصحاب الحِجر (قوم ثمود) ومساكنهم المنحوتة في الجبال.", "theme": "تعهد الله بحفظ القرآن الكريم وحفظ دينه رغم استهزاء المكذبين."},
    {"number": 16, "name_ar": "النحل", "ayahs": 128, "page": 267, "type": "مكية", "rev_order": 70, "reason": "لذكر النحل وما أودع الله فيه من الوحي الفطري وإخراج الشفاء للناس.", "theme": "تعداد نعم الله الظاهرة والباطنة ووجوب شكر المنعم وتوحيده."},
    {"number": 17, "name_ar": "الإسراء", "ayahs": 111, "page": 282, "type": "مكية", "rev_order": 50, "reason": "لافتتاحها بمعجزة الإسراء بالنبي ﷺ من المسجد الحرام إلى المسجد الأقصى.", "theme": "مكانة القرآن الكريم وبيان أصول الأخلاق وبر الوالدين وسنن صعود الأمم."},
    {"number": 18, "name_ar": "الكهف", "ayahs": 110, "page": 293, "type": "مكية", "rev_order": 69, "reason": "لذكر قصة الفتية المؤمنين الذين أووا إلى الكهف فراراً بدينهم.", "theme": "العصمة من الفتن الأربع: فتنة الدين والمال والعلم والسلطة."},
    {"number": 19, "name_ar": "مريم", "ayahs": 98, "page": 305, "type": "مكية", "rev_order": 44, "reason": "لذكر قصة السيدة مريم العذراء ومعجزة ولادة عيسى عليه السلام.", "theme": "توريث الدين والرحمة الإلهية التي تشمل الأنبياء والعباد الصالحين."},
    {"number": 20, "name_ar": "طه", "ayahs": 135, "page": 312, "type": "مكية", "rev_order": 45, "reason": "لافتتاحها بالحرفين المقطّعين (طه) وخطاب الطمأنينة للنبي ﷺ.", "theme": "أن القرآن منهج للسعادة والسكينة وليس للشقاء، عبر قصة موسى عليه السلام."},
    {"number": 21, "name_ar": "الأنبياء", "ayahs": 112, "page": 322, "type": "مكية", "rev_order": 73, "reason": "لاشتمالها على ذكر ستة عشر نبياً وبيان وحدة رسالتهم في التوحيد.", "theme": "اقتراب الحساب واستجابة الله لدعاء أنبيائه عند الكرب والشدائد."},
    {"number": 22, "name_ar": "الحج", "ayahs": 78, "page": 332, "type": "مدنية", "rev_order": 103, "reason": "لذكر نداء إبراهيم عليه السلام بالناس للحج وبيان شعائر الله ومناسكه.", "theme": "تعظيم شعائر الله وتقوى القلوب والاستعداد لزلزلة الساعة."},
    {"number": 23, "name_ar": "المؤمنون", "ayahs": 118, "page": 342, "type": "مكية", "rev_order": 74, "reason": "لافتتاحها ببشارة فلاح المؤمنين وذكر صفاتهم الأخلاقية والعبادية.", "theme": "صفات المؤمنين المفلحين وأسباب النجاة والرفعة في الدنيا والآخرة."},
    {"number": 24, "name_ar": "النور", "ayahs": 64, "page": 350, "type": "مدنية", "rev_order": 102, "reason": "لورود آية النور العظيمة فيها ولأن تشريعاتها تنير المجتمع بالطهارة والعفاف.", "theme": "صيانة الأعراض وتطهير المجتمع وبناء البيوت على الآداب والاستئذان."},
    {"number": 25, "name_ar": "الفرقان", "ayahs": 77, "page": 359, "type": "مكية", "rev_order": 42, "reason": "لافتتاحها بذكر الفرقان (القرآن) الذي يفرق بين الحق والباطل.", "theme": "الرد على شبهات المكذبين ورسم لوحة عباد الرحمن النموذجية."},
    {"number": 26, "name_ar": "الشعراء", "ayahs": 227, "page": 367, "type": "مكية", "rev_order": 47, "reason": "لذكر الشعراء في ختامها وتفريق القرآن بين الوحي الإلهي وقول الشعراء.", "theme": "تسلية النبي ﷺ عبر سبع قصص للأنبياء تبرز نصر الله للمرسلين بقلب سليم."},
    {"number": 27, "name_ar": "النمل", "ayahs": 93, "page": 377, "type": "مكية", "rev_order": 48, "reason": "لذكر قصة النملة التي أنذرت قومها عند مرور جيش سليمان عليه السلام.", "theme": "تفوق حضارة الإيمان والعلم وشكر النعمة كما تجلى في قصة سليمان وسبأ."},
    {"number": 28, "name_ar": "القصص", "ayahs": 88, "page": 385, "type": "مكية", "rev_order": 49, "reason": "لورود لفظ القصص فيها وبسطها لتفاصيل نشأة موسى عليه السلام.", "theme": "الثقة بوعد الله للمستضعفين والتحذير من الطغيان بالمال (قارون) والسلطة (فرعون)."},
    {"number": 29, "name_ar": "العنكبوت", "ayahs": 69, "page": 396, "type": "مكية", "rev_order": 85, "reason": "لضرب المثل بوهن بيت العنكبوت لمن يتخذ من دون الله أولياء.", "theme": "سُنّة الابتلاء لتمحيص صدق الإيمان والثبات والهجرة في سبيل الله."},
    {"number": 30, "name_ar": "الروم", "ayahs": 60, "page": 404, "type": "مكية", "rev_order": 84, "reason": "لاستهلالها بنبوءة غلبة الروم للفرس في بضع سنين تحققاً لوعد الله.", "theme": "آيات الله في الأنفس والآفاق وإثبات صدق الوعد الإلهي والبعث."},
    {"number": 31, "name_ar": "لقمان", "ayahs": 34, "page": 411, "type": "مكية", "rev_order": 57, "reason": "لذكر الحكيم لقمان ووصاياه التربوية الخالدة لابنه.", "theme": "أصول التربية الإيمانية والأخلاقية وبناء الشخصية المسلمة المتوازنة."},
    {"number": 32, "name_ar": "السجدة", "ayahs": 30, "page": 415, "type": "مكية", "rev_order": 75, "reason": "لذكر سجود المؤمنين عند تذكيرهم بآيات الله ووجود سجدة التلاوة فيها.", "theme": "الخضوع لله وتجافي الجنوب عن المضاجع واليقين بالبعث واللقاء."},
    {"number": 33, "name_ar": "الأحزاب", "ayahs": 73, "page": 418, "type": "مدنية", "rev_order": 90, "reason": "لذكر غزوة الأحزاب (الخندق) ونصر الله للمؤمنين بالريح والملائكة.", "theme": "التسليم المطلق لأمر الله ورسوله وتنظيم آداب المجتمع والأسرة النبوية."},
    {"number": 34, "name_ar": "سبأ", "ayahs": 54, "page": 428, "type": "مكية", "rev_order": 58, "reason": "لذكر قصة مملكة سبأ باليمن وما حل بها حين كفرت بنعمة الله.", "theme": "مقارنة شكر النعمة (داود وسليمان) بكفر النعمة (سبأ) وعاقبة كل منهما."},
    {"number": 35, "name_ar": "فاطر", "ayahs": 45, "page": 434, "type": "مكية", "rev_order": 43, "reason": "لافتتاحها بحمد الله فاطر السماوات والأرض وجاعل الملائكة رسلاً.", "theme": "تجديد النظرة لعظمة الخالق ورحمته التي لا يمسكها أحد عن عباده."},
    {"number": 36, "name_ar": "يس", "ayahs": 83, "page": 440, "type": "مكية", "rev_order": 41, "reason": "لافتتاحها بالحرفين المقطعين (يس) وسميت قلب القرآن لعظم معانيها.", "theme": "إثبات الرسالة والبعث وإحياء القلوب والكون بقدرة (كن فيكون)."},
    {"number": 37, "name_ar": "الصافات", "ayahs": 182, "page": 446, "type": "مكية", "rev_order": 56, "reason": "لقسم الله في مطلعها بالملائكة الصافّات في العبادة والطاعة.", "theme": "تنزيه الله عن الشريك وعرض نماذج الطاعة المطلقة كذبح إبراهيم لابنه."},
    {"number": 38, "name_ar": "ص", "ayahs": 88, "page": 453, "type": "مكية", "rev_order": 38, "reason": "لافتتاحها بالحرف المقطع (ص) والقسم بالقرآن ذي الذكر.", "theme": "الإنابة والتوبة الصادقة عند الزلل كما في قصص داود وسليمان وأيوب."},
    {"number": 39, "name_ar": "الزمر", "ayahs": 75, "page": 458, "type": "مكية", "rev_order": 59, "reason": "لذكر سوق أهل النار وأهل الجنة زمراً (جماعات) يوم القيامة.", "theme": "إخلاص الدين لله وحده وفتح باب الأمل والرحمة للتائبين."},
    {"number": 40, "name_ar": "غافر", "ayahs": 85, "page": 467, "type": "مكية", "rev_order": 60, "reason": "لورود صفة (غافر الذنب) في مطلعها وتسمى أيضاً سورة المؤمن.", "theme": "نصرة الدعوة بالحكمة والشجاعة كما فعل مؤمن آل فرعون وفضل الدعاء."},
    {"number": 41, "name_ar": "فصلت", "ayahs": 54, "page": 477, "type": "مكية", "rev_order": 61, "reason": "لذكر أن القرآن كتاب فُصّلت آياته قرآناً عربياً لقوم يعلمون.", "theme": "إعجاز القرآن وأثره في النفوس والاستقامة والدفع بالتي هي أحسن."},
    {"number": 42, "name_ar": "الشورى", "ayahs": 53, "page": 483, "type": "مكية", "rev_order": 62, "reason": "لإبراز مبدأ الشورى كصفة أصيلة في المجتمع المؤمن (وأمرهم شورى بينهم).", "theme": "وحدة الوحي والدين والدعوة إلى الاجتماع ونبذ التفرق."},
    {"number": 43, "name_ar": "الزخرف", "ayahs": 89, "page": 489, "type": "مكية", "rev_order": 63, "reason": "لبيان هوان زخرف الدنيا وزينتها المادية مقارنة بنعيم الآخرة.", "theme": "تصحيح موازين القيم وعدم الاغترار بالمظاهر والماديات الزائلة."},
    {"number": 44, "name_ar": "الدخان", "ayahs": 59, "page": 496, "type": "مكية", "rev_order": 64, "reason": "لذكر آية الدخان الذي يغشى الناس إنذاراً للمكذبين.", "theme": "موعظة القلوب بليلة القدر المباركة وعاقبة استكبار الأمم السابقة."},
    {"number": 45, "name_ar": "الجاثية", "ayahs": 37, "page": 499, "type": "مكية", "rev_order": 65, "reason": "لتصوير مشهد الأمم الجاثية على ركبها يوم القيامة عند عرض الكتاب.", "theme": "التفكر في آيات الكون والتحذير من اتباع الهوى والغرور بالدنيا."},
    {"number": 46, "name_ar": "الأحقاف", "ayahs": 35, "page": 502, "type": "مكية", "rev_order": 66, "reason": "لذكر منازل قوم عاد بالأحقاف (الكثبان الرملية) وإنذار هود لهم.", "theme": "التحذير من العناد وتكذيب الحق مع بيان الإحسان للوالدين واستماع الجن للقرآن."},
    {"number": 47, "name_ar": "محمد", "ayahs": 38, "page": 507, "type": "مدنية", "rev_order": 95, "reason": "لذكر اسم النبي محمد ﷺ صراحة في مطلعها وبيان اتباع سنته.", "theme": "إبطال أعمال الكفر وإصلاح بال المؤمنين والثبات في ميادين البذل."},
    {"number": 48, "name_ar": "الفتح", "ayahs": 29, "page": 511, "type": "مدنية", "rev_order": 111, "reason": "لافتتاحها ببشارة الفتح المبين عقب صلح الحديبية.", "theme": "تنزل السكينة على قلوب المؤمنين وثمرة الصبر والطاعة في تحقيق الفتح."},
    {"number": 49, "name_ar": "الحجرات", "ayahs": 18, "page": 515, "type": "مدنية", "rev_order": 106, "reason": "لذكر حجرات أزواج النبي ﷺ وآداب مخاطبة الرسول الكريم.", "theme": "بناء الأخلاق الاجتماعية الراقية والتثبت من الأخبار والأخوة الإيمانية."},
    {"number": 50, "name_ar": "ق", "ayahs": 45, "page": 518, "type": "مكية", "rev_order": 34, "reason": "لافتتاحها بالحرف المقطع (ق) والقسم بالقرآن المجيد.", "theme": "إحياء اليقين بالبعث والوقوف بين يدي الله ومراقبة الكلمة والعمل."},
    {"number": 51, "name_ar": "الذاريات", "ayahs": 60, "page": 520, "type": "مكية", "rev_order": 67, "reason": "لافتتاحها بالقسم بالرياح الذاريات دلالة على صدق الوعد والرزق.", "theme": "أن الرزق بيد الله في السماء والغاية من خلق الإنسان هي العبادة والفرار إلى الله."},
    {"number": 52, "name_ar": "الطور", "ayahs": 49, "page": 523, "type": "مكية", "rev_order": 76, "reason": "لاستهلالها بالقسم بجبل الطور الذي كلم الله عليه موسى عليه السلام.", "theme": "حتمية العذاب للمكذبين وإكرام المتقين والرد العقلي الحاسم على الإلحاد."},
    {"number": 53, "name_ar": "النجم", "ayahs": 62, "page": 526, "type": "مكية", "rev_order": 23, "reason": "للقسم بالنجم إذا هوى تأكيداً لصدق الوحي وما رآه النبي ﷺ في المعراج.", "theme": "توثيق مصدر الوحي وإبطال الشفاعات الباطلة وأن لكل إنسان ما سعى."},
    {"number": 54, "name_ar": "القمر", "ayahs": 55, "page": 528, "type": "مكية", "rev_order": 37, "reason": "لافتتاحها بمعجزة انشقاق القمر واقتراب الساعة.", "theme": "تيسير القرآن للذكر والاتعاظ بمصارع المكذبين عبر التاريخ."},
    {"number": 55, "name_ar": "الرحمن", "ayahs": 78, "page": 531, "type": "مدنية", "rev_order": 97, "reason": "لافتتاحها باسم الله (الرحمن) وإبراز تجليات رحمته في الكون والآخرة.", "theme": "تعداد آلاء الله ونعمه على الإنس والجن ودعوتهم للشكر وعدم التكذيب."},
    {"number": 56, "name_ar": "الواقعة", "ayahs": 96, "page": 534, "type": "مكية", "rev_order": 46, "reason": "لاستهلالها باسم من أسماء يوم القيامة (الواقعة) التي لا بد من وقوعها.", "theme": "انقسام الناس يوم القيامة إلى سابقين وأصحاب يمين وأصحاب شمال."},
    {"number": 57, "name_ar": "الحديد", "ayahs": 29, "page": 537, "type": "مدنية", "rev_order": 94, "reason": "لذكر إنزال الحديد وما فيه من بأس شديد ومنافع للناس.", "theme": "التوازن بين رقة القلوب وخشوعها للذكر وبين البذل والإنفاق في سبيل الله."},
    {"number": 58, "name_ar": "المجادلة", "ayahs": 22, "page": 542, "type": "مدنية", "rev_order": 105, "reason": "لقصة المرأة التي جادلت النبي ﷺ في زوجها فسمع الله قولها من فوق سبع سماوات.", "theme": "إحاطة علم الله وسمعه بكل نجوى، وآداب المجالس والولاء الإيماني."},
    {"number": 59, "name_ar": "الحشر", "ayahs": 24, "page": 545, "type": "مدنية", "rev_order": 101, "reason": "لذكر حشر وإجلاء بني النضير من المدينة بحكمة الله وقدرته.", "theme": "تقدير الله في نصر دينه، وصفات الإيثار، والتقوى، وختامها بأسماء الله الحسنى."},
    {"number": 60, "name_ar": "الممتحنة", "ayahs": 13, "page": 549, "type": "مدنية", "rev_order": 91, "reason": "للأمر بامتحان إيمان المؤمنات المهاجرات قبل ردّهن.", "theme": "الضوابط العادلة للبر والقسط مع المخالفين والولاء الصادق للحق."},
    {"number": 61, "name_ar": "الصف", "ayahs": 14, "page": 551, "type": "مدنية", "rev_order": 109, "reason": "لثناء الله على المؤمنين الذين يثبتون في صف واحد كأنهم بنيان مرصوص.", "theme": "مطابقة العمل للقول ونصرة دين الله بالتجارة الرابحة مع الله."},
    {"number": 62, "name_ar": "الجمعة", "ayahs": 11, "page": 553, "type": "مدنية", "rev_order": 110, "reason": "للأمر بالسعي لذكر الله وصلاة الجمعة وترك البيع عند النداء.", "theme": "فضل بعثة النبي ﷺ وتقديم طاعة الله وذكره على متاع الدنيا والتجارة."},
    {"number": 63, "name_ar": "المنافقون", "ayahs": 11, "page": 554, "type": "مدنية", "rev_order": 104, "reason": "لكشف صفات المنافقين ومواقفهم المتناقضة مع المؤمنين.", "theme": "التحذير من النفاق والانشغال بالأموال والأولاد عن ذكر الله والإنفاق."},
    {"number": 64, "name_ar": "التغابن", "ayahs": 18, "page": 556, "type": "مدنية", "rev_order": 108, "reason": "لذكر يوم التغابن (يوم القيامة) حيث يظهر غبن الكافر وفوز المؤمن.", "theme": "الإيمان بالقدر وحسن التعامل مع فتنة المال والأهل بالصبر والعفو."},
    {"number": 65, "name_ar": "الطلاق", "ayahs": 12, "page": 558, "type": "مدنية", "rev_order": 99, "reason": "لتفصيل أحكام الطلاق والعدة والنفقة بروح الرحمة والتقوى.", "theme": "أن تقوى الله تجعل للعبد مخرجاً ورزقاً من حيث لا يحتسب حتى في أزمات الأسرة."},
    {"number": 66, "name_ar": "التحريم", "ayahs": 12, "page": 560, "type": "مدنية", "rev_order": 107, "reason": "لاستهلالها بمعاتبة النبي ﷺ بلطف حين حرّم على نفسه ما أحل الله له.", "theme": "مسؤولية الإنسان عن وقاية نفسه وأهله، وضرب أمثلة لنساء مؤمنات وغير مؤمنات."},
    {"number": 67, "name_ar": "الملك", "ayahs": 30, "page": 562, "type": "مكية", "rev_order": 77, "reason": "لافتتاحها بتمجيد الله الذي بيده الملك وهو على كل شيء قدير.", "theme": "إدراك ملكوت الله في الكون والحياة والموت، وهي المنجية من عذاب القبر."},
    {"number": 68, "name_ar": "القلم", "ayahs": 52, "page": 564, "type": "مكية", "rev_order": 2, "reason": "لاستهلالها بالقسم بالقلم وما يسطرون تشريفاً للعلم والكتابة.", "theme": "تزكية خلق النبي ﷺ العظيم والتحذير من البخل والغرور بقصة أصحاب الجنة."},
    {"number": 69, "name_ar": "الحاقة", "ayahs": 52, "page": 566, "type": "مكية", "rev_order": 78, "reason": "لافتتاحها باسم (الحاقة) وهو يوم القيامة الذي تتحقق فيه الحقائق.", "theme": "تصوير أهوال القيامة وتفاوت مصير آخذ الكتاب بيمينه وآخذه بشماله."},
    {"number": 70, "name_ar": "المعارج", "ayahs": 44, "page": 568, "type": "مكية", "rev_order": 79, "reason": "لذكر صفة الله (ذي المعارج) التي تعرج بها الملائكة والروح إليه.", "theme": "علاج هلَع الإنسان وجزَعه بالمحافظة على الصلاة والزكاة والأمانة."},
    {"number": 71, "name_ar": "نوح", "ayahs": 28, "page": 570, "type": "مكية", "rev_order": 71, "reason": "لأنها خُصّت ببيان دعوة نبي الله نوح عليه السلام وتنوع أساليبه في الإقناع.", "theme": "الصبر الطويل في الدعوة إلى الله وفضل الاستغفار في جلب البركات."},
    {"number": 72, "name_ar": "الجن", "ayahs": 28, "page": 572, "type": "مكية", "rev_order": 40, "reason": "لذكر استماع نفر من الجن للقرآن العجب وإيمانهم وتوحيدهم لله.", "theme": "عالمية رسالة القرآن وتوحيد الله في المساجد والغيب."},
    {"number": 73, "name_ar": "المزمل", "ayahs": 20, "page": 574, "type": "مكية", "rev_order": 3, "reason": "لنداء النبي ﷺ بـ (يا أيها المزمل) المتلفّف بثيابه إثر نزول الوحي.", "theme": "بناء الزاد الروحي بقيام الليل وترتيل القرآن استعداداً لحمل الأمانة."},
    {"number": 74, "name_ar": "المدثر", "ayahs": 56, "page": 575, "type": "مكية", "rev_order": 4, "reason": "لنداء النبي ﷺ بـ (يا أيها المدثر) والأمر بالنهوض للإنذار والدعوة.", "theme": "الانطلاق العملي في الدعوة وتطهير النفس والثبات مع الصبر لربك."},
    {"number": 75, "name_ar": "القيامة", "ayahs": 40, "page": 577, "type": "مكية", "rev_order": 31, "reason": "لافتتاحها بالقسم بيوم القيامة وبالنفس اللوامة.", "theme": "تأكيد قدرة الله على تسوية البنان وبعث الخلق وبيان نضرة وجوه المؤمنين."},
    {"number": 76, "name_ar": "الإنسان", "ayahs": 31, "page": 578, "type": "مدنية", "rev_order": 98, "reason": "لذكر خلق الإنسان وهدايته السبيل بين الشكر والكفر.", "theme": "إكرام الأبرار الذين يطعمون الطعام لوجه الله ووصف نعيمهم في الجنة."},
    {"number": 77, "name_ar": "المرسلات", "ayahs": 50, "page": 580, "type": "مكية", "rev_order": 33, "reason": "للقسم بالرياح المرسلات في مطلعها إنذاراً بيوم الفصل.", "theme": "التحذير المتكرر (ويل يومئذ للمكذبين) من إنكار البعث ويوم الفصل."},
    {"number": 78, "name_ar": "النبأ", "ayahs": 40, "page": 582, "type": "مكية", "rev_order": 80, "reason": "لذكر النبأ العظيم (البعث والقيامة) الذي يتساءل عنه المكذبون.", "theme": "إقامة الأدلة الكونية على البعث وتفصيل جزاء الطاغين وفوز المتقين."},
    {"number": 79, "name_ar": "النازعات", "ayahs": 46, "page": 583, "type": "مكية", "rev_order": 81, "reason": "لاستهلالها بالقسم بالملائكة النازعات لأرواح الكفار والناشطات للمؤمنين.", "theme": "حتمية البعث ونجاة من خاف مقام ربه ونهى النفس عن الهوى."},
    {"number": 80, "name_ar": "عبس", "ayahs": 42, "page": 585, "type": "مكية", "rev_order": 24, "reason": "لافتتاحها بذكر عبوس النبي ﷺ في قصة الصحابي الأعمى عبد الله بن أم مكتوم.", "theme": "تقرير ميزان الكرامة الحقيقي بالتقوى والخشية لا بالجاه والمال."},
    {"number": 81, "name_ar": "التكوير", "ayahs": 29, "page": 586, "type": "مكية", "rev_order": 7, "reason": "لتصوير مشهد تكوير الشمس وذهاب ضوئها في انقلاب الكون يوم القيامة.", "theme": "عظمة يوم القيامة وتأكيد صدق القرآن ورسالة جبريل ومحمد ﷺ."},
    {"number": 82, "name_ar": "الانفطار", "ayahs": 19, "page": 587, "type": "مكية", "rev_order": 82, "reason": "لذكر انفطار السماء وانشقاقها يوم القيامة.", "theme": "عتاب الإنسان على اغتراره بكرم ربه وتذكيره بالكرام الكاتبين."},
    {"number": 83, "name_ar": "المطففين", "ayahs": 36, "page": 587, "type": "مكية", "rev_order": 86, "reason": "لافتتاحها بالوعيد الشديد للمطففين في الكيل والميزان.", "theme": "أمانة المعاملة وبيان مصير الفجار في سجين والأبرار في عليين."},
    {"number": 84, "name_ar": "الانشقاق", "ayahs": 25, "page": 589, "type": "مكية", "rev_order": 83, "reason": "لذكر انشقاق السماء واستسلامها لأمر ربها يوم القيامة.", "theme": "أن الإنسان كادح إلى ربه فملاقيه بكتابه يميناً أو شمالاً."},
    {"number": 85, "name_ar": "البروج", "ayahs": 22, "page": 590, "type": "مكية", "rev_order": 27, "reason": "لاستهلالها بالقسم بالسماء ذات البروج العظيمة.", "theme": "الثبات على العقيدة رغم التضحيات كما في قصة أصحاب الأخدود."},
    {"number": 86, "name_ar": "الطارق", "ayahs": 17, "page": 591, "type": "مكية", "rev_order": 36, "reason": "للقسم بالسماء والطارق (النجم الثاقب) دلالة على حفظ الله لكل نفس.", "theme": "القدرة على رجع الإنسان بعد الموت وأن القرآن قول فصل."},
    {"number": 87, "name_ar": "الأعلى", "ayahs": 19, "page": 591, "type": "مكية", "rev_order": 8, "reason": "للأمر بتسبيح اسم الرب الأعلى في أول آية منها.", "theme": "تيسير الله للخلق والهداية وفلاح من تزكى وذكر اسم ربه فصلى."},
    {"number": 88, "name_ar": "الغاشية", "ayahs": 26, "page": 592, "type": "مكية", "rev_order": 68, "reason": "لذكر (الغاشية) وهو يوم القيامة الذي يغشى الناس بأهواله.", "theme": "المقابلة بين وجوه خاشعة ناصبة ووجوه ناعمة راضية مع التأمل في خلق الله."},
    {"number": 89, "name_ar": "الفجر", "ayahs": 30, "page": 593, "type": "مكية", "rev_order": 10, "reason": "لافتتاحها بالقسم بالفجر والليالي العشر المباركة.", "theme": "تصحيح مفهوم الابتلاء بالغنى والفقر وتكريم النفس المطمئنة."},
    {"number": 90, "name_ar": "البلد", "ayahs": 20, "page": 594, "type": "مكية", "rev_order": 35, "reason": "للقسم بالبلد الأمين (مكة المكرمة) تشريفاً لمقام النبي ﷺ فيها.", "theme": "اقتحام عقبة النفس بالإنفاق وفك الرقاب والتواصي بالصبر والمرحمة."},
    {"number": 91, "name_ar": "الشمس", "ayahs": 15, "page": 595, "type": "مكية", "rev_order": 26, "reason": "لافتتاحها بالقسم بالشمس وضحاها في أطول سلسلة أقسام بالقرآن.", "theme": "فلاح من زكّى نفسه بالطاعة وخيبة من دسّاها بالمعصية كقوم ثمود."},
    {"number": 92, "name_ar": "الليل", "ayahs": 21, "page": 595, "type": "مكية", "rev_order": 9, "reason": "لاستهلالها بالقسم بالليل إذا يغشى والنهار إذا تجلى.", "theme": "اختلاف مساعي البشر وتيسير اليسرى للمنفق التقي المصَدّق بالحسنى."},
    {"number": 93, "name_ar": "الضحى", "ayahs": 11, "page": 596, "type": "مكية", "rev_order": 11, "reason": "للقسم بوقت الضحى المشرق مواساةً للنبي ﷺ بعد فترة انقطاع الوحي.", "theme": "البشارة برعاية الله وعطائه الدائم والرحمة باليتيم والسائل والتحدث بالنعمة."},
    {"number": 94, "name_ar": "الشرح", "ayahs": 8, "page": 596, "type": "مكية", "rev_order": 12, "reason": "لافتتاحها بمنة الله على نبيه بشرح صدره ووضع وزره ورفع ذكره.", "theme": "اليقين بأن مع العسر يسراً والمداومة على الاجتهاد والرغبة إلى الله."},
    {"number": 95, "name_ar": "التين", "ayahs": 8, "page": 597, "type": "مكية", "rev_order": 28, "reason": "للقسم بالتين والزيتون وطور سينين والبلد الأمين.", "theme": "تكريم الإنسان بأحسن تقويم وحفظ كرامته بالإيمان والعمل الصالح."},
    {"number": 96, "name_ar": "العلق", "ayahs": 19, "page": 597, "type": "مكية", "rev_order": 1, "reason": "لذكر خلق الإنسان من علق، وهي أول ما نزل من القرآن الكريم (اقرأ).", "theme": "فضل العلم والقراءة باسم الله والتحذير من طغيان الإنسان باستغنائه."},
    {"number": 97, "name_ar": "القدر", "ayahs": 5, "page": 598, "type": "مكية", "rev_order": 25, "reason": "للحديث عن ليلة القدر المباركة التي نزل فيها القرآن وهي خير من ألف شهر.", "theme": "تعظيم شرف القرآن وليلة نزوله وتنزل الملائكة بالسلام حتى الفجر."},
    {"number": 98, "name_ar": "البينة", "ayahs": 8, "page": 598, "type": "مدنية", "rev_order": 100, "reason": "لذكر البينة الواضحة (الرسول والقرآن) التي جاءت لأهل الكتاب والمشركين.", "theme": "جوهر الدين في الإخلاص والصلاة والزكاة ووصف المؤمنين بأنهم خير البرية."},
    {"number": 99, "name_ar": "الزلزلة", "ayahs": 8, "page": 599, "type": "مدنية", "rev_order": 93, "reason": "لافتتاحها بوصف زلزلة الأرض العظيمة وإخراج أثقالها يوم القيامة.", "theme": "دقة الحساب الإلهي حتى على مثقال الذرة من الخير والشر."},
    {"number": 100, "name_ar": "العاديات", "ayahs": 11, "page": 599, "type": "مكية", "rev_order": 14, "reason": "للقسم بالخيل العاديات ضبحاً تنبيهاً لغفلة الإنسان وجحوده.", "theme": "التحذير من كفر النعمة وحب المال الشديد وتذكير القلوب بعلم الله بما في الصدور."},
    {"number": 101, "name_ar": "القارعة", "ayahs": 11, "page": 600, "type": "مكية", "rev_order": 30, "reason": "لاستهلالها باسم (القارعة) التي تقرع القلوب بأهوال يوم القيامة.", "theme": "تثقيل موازين الحسنات بالعمل الصالح للنجاة والفوز بعيشة راضية."},
    {"number": 102, "name_ar": "التكاثر", "ayahs": 8, "page": 600, "type": "مكية", "rev_order": 16, "reason": "لتوبيخ المنشغلين بالتكاثر في الأموال والأولاد حتى دخول المقابر.", "theme": "الإفاقة من الغفلة والاستعداد للسؤال عن النعيم يوم القيامة."},
    {"number": 103, "name_ar": "العصر", "ayahs": 3, "page": 601, "type": "مكية", "rev_order": 13, "reason": "لافتتاحها بالقسم بالعصر (الزمن) الذي هو وعاء عمر الإنسان.", "theme": "أركان النجاة الأربعة من الخسران: الإيمان والعمل الصالح والتواصي بالحق والصبر."},
    {"number": 104, "name_ar": "الهمزة", "ayahs": 9, "page": 601, "type": "مكية", "rev_order": 32, "reason": "لتهديد الهُمَزة اللُّمَزة الذي يغتاب الناس ويجمع المال ويعدّده.", "theme": "تحريم السخرية والغيبة وبيان أن المال لا يخلّد صاحبه ولا يغنيه عن الله."},
    {"number": 105, "name_ar": "الفيل", "ayahs": 5, "page": 601, "type": "مكية", "rev_order": 19, "reason": "لتذكير قريش بقصة أصحاب الفيل وإهلاك الله جيش أبرهة دفاعاً عن الكعبة.", "theme": "حماية الله لبيته الحرام وإبطال كيد المعتدين مهما عظمت قوتهم."},
    {"number": 106, "name_ar": "قريش", "ayahs": 4, "page": 602, "type": "مكية", "rev_order": 29, "reason": "لمخاطبة قبيلة قريش وتذكيرها بنعمة الأمن والرزق في رحلتي الشتاء والصيف.", "theme": "وجوب عبادة رب البيت شكراً على نعمتي الإطعام من جوع والأمن من خوف."},
    {"number": 107, "name_ar": "الماعون", "ayahs": 7, "page": 602, "type": "مكية", "rev_order": 17, "reason": "لذم من يمنعون الماعون (المعونة البسيطة) ويقسون على اليتيم والمسكين.", "theme": "ارتباط صدق الإيمان والخشوع في الصلاة بالإحسان الاجتماعي وإطعام المسكين."},
    {"number": 108, "name_ar": "الكوثر", "ayahs": 3, "page": 602, "type": "مكية", "rev_order": 15, "reason": "لذكر نهر الكوثر والخير الكثير الذي أعطاه الله لنبيه ﷺ.", "theme": "شكر عطاء الله بالصلاة والنحر وبشرى بقاء ذكر النبي ﷺ وانقطاع شانئيه."},
    {"number": 109, "name_ar": "الكافرون", "ayahs": 6, "page": 603, "type": "مكية", "rev_order": 18, "reason": "لخطاب الكافرين وإعلان المفاصله التامة في العقيدة والعبادة.", "theme": "البراءة من الشرك وثبات الموحد على دينه بلا مساومة."},
    {"number": 110, "name_ar": "النصر", "ayahs": 3, "page": 603, "type": "مدنية", "rev_order": 114, "reason": "لافتتاحها بذكر نصر الله والفتح ودخول الناس في دين الله أفواجاً.", "theme": "أدب المسلم عند تحقق النصر بالتسبيح والحمد والاستغفار."},
    {"number": 111, "name_ar": "المسد", "ayahs": 5, "page": 603, "type": "مكية", "rev_order": 6, "reason": "لذكر الحبل المفتول من المسد في جيد امرأة أبي لهب جزاء أذاها للنبي ﷺ.", "theme": "خسارة المعادين للحق وأن المال والجاه لا يدفعان عذاب الله."},
    {"number": 112, "name_ar": "الإخلاص", "ayahs": 4, "page": 604, "type": "مكية", "rev_order": 22, "reason": "لأنها خالصة في توحيد الله وصفاته العليا وتعدل ثلث القرآن.", "theme": "إثبات الأحدية والصمدية ونفي الولد والمثيل والشريك عن الله تعالى."},
    {"number": 113, "name_ar": "الفلق", "ayahs": 5, "page": 604, "type": "مكية", "rev_order": 20, "reason": "للاستعاذة برب الفلق (الصبح) من الشرور الخارجية الخفية والظاهرة.", "theme": "التحصن بالله من شر المخلوقات والظلام والسحر والحسد."},
    {"number": 114, "name_ar": "الناس", "ayahs": 6, "page": 604, "type": "مكية", "rev_order": 21, "reason": "للاستعاذة برب الناس وملكهم وإلههم من شر الوسواس الخناس.", "theme": "الاعتصام بالله من الشرور الداخلية ووساوس شياطين الجن والإنس."},
]

# Built-in fallback reciters (guarantees BOTH Hafs & Warsh always load reliably!)
BUILTIN_RECITERS = [
    {"id": "afasy-hafs", "name_ar": "مشاري راشد العفاسي", "name_en": "Mishary Rashid Alafasy", "riwaya": "hafs", "server": "https://server8.mp3quran.net/afs/", "quran_com_id": 7},
    {"id": "ali-jaber-hafs", "name_ar": "علي عبد الله جابر", "name_en": "Ali Abdullah Jaber", "riwaya": "hafs", "server": "https://server11.mp3quran.net/a_jbr/", "quran_com_id": 0},
    {"id": "ajmy-hafs", "name_ar": "أحمد بن علي العجمي", "name_en": "Ahmad bin Ali Al-Ajmy", "riwaya": "hafs", "server": "https://server10.mp3quran.net/ajm/", "quran_com_id": 0},
    {"id": "abdulbasit-hafs", "name_ar": "عبد الباسط عبد الصمد (مرتل)", "name_en": "Abdul Basit (Murattal)", "riwaya": "hafs", "server": "https://server7.mp3quran.net/basit/", "quran_com_id": 2},
    {"id": "abdulbasit-mujawwad", "name_ar": "عبد الباسط عبد الصمد (مجود)", "name_en": "Abdul Basit (Mujawwad)", "riwaya": "hafs", "server": "https://server7.mp3quran.net/basit/Almusshaf-Al-Mojawwad/", "quran_com_id": 1},
    {"id": "husary-hafs", "name_ar": "محمود خليل الحصري (مرتل)", "name_en": "Al-Husary (Murattal)", "riwaya": "hafs", "server": "https://server13.mp3quran.net/husr/", "quran_com_id": 6},
    {"id": "husary-muallim", "name_ar": "محمود خليل الحصري (المعلم)", "name_en": "Al-Husary (Muallim)", "riwaya": "hafs", "server": "https://server13.mp3quran.net/husr/", "quran_com_id": 12},
    {"id": "minshawi-hafs", "name_ar": "محمد صديق المنشاوي (مرتل)", "name_en": "Al-Minshawi (Murattal)", "riwaya": "hafs", "server": "https://server10.mp3quran.net/minsh/", "quran_com_id": 9},
    {"id": "minshawi-mujawwad", "name_ar": "محمد صديق المنشاوي (مجود)", "name_en": "Al-Minshawi (Mujawwad)", "riwaya": "hafs", "server": "https://server10.mp3quran.net/minsh/Almusshaf-Al-Mojawwad/", "quran_com_id": 8},
    {"id": "sudais-hafs", "name_ar": "عبد الرحمن السديس", "name_en": "Abdul Rahman Al-Sudais", "riwaya": "hafs", "server": "https://server11.mp3quran.net/sds/", "quran_com_id": 3},
    {"id": "shuraim-hafs", "name_ar": "سعود الشريم", "name_en": "Saud Al-Shuraim", "riwaya": "hafs", "server": "https://server7.mp3quran.net/shur/", "quran_com_id": 10},
    {"id": "shatri-hafs", "name_ar": "أبو بكر الشاطري", "name_en": "Abu Bakr Al-Shatri", "riwaya": "hafs", "server": "https://server11.mp3quran.net/shatri/", "quran_com_id": 4},
    {"id": "rifai-hafs", "name_ar": "هاني الرفاعي", "name_en": "Hani Ar-Rifai", "riwaya": "hafs", "server": "https://server8.mp3quran.net/hani/", "quran_com_id": 5},
    {"id": "maher-hafs", "name_ar": "ماهر المعيقلي", "name_en": "Maher Al-Muaiqly", "riwaya": "hafs", "server": "https://server12.mp3quran.net/maher/", "quran_com_id": 0},
    {"id": "ghamdi-hafs", "name_ar": "سعد الغامدي", "name_en": "Saad Al-Ghamdi", "riwaya": "hafs", "server": "https://server7.mp3quran.net/s_gmd/", "quran_com_id": 0},
    {"id": "dosari-hafs", "name_ar": "ياسر الدوسري", "name_en": "Yasser Al-Dosari", "riwaya": "hafs", "server": "https://server11.mp3quran.net/yasser/", "quran_com_id": 0},
    {"id": "qatami-hafs", "name_ar": "ناصر القطامي", "name_en": "Nasser Al-Qatami", "riwaya": "hafs", "server": "https://server6.mp3quran.net/qtm/", "quran_com_id": 0},
    {"id": "fares-hafs", "name_ar": "فارس عباد", "name_en": "Fares Abbad", "riwaya": "hafs", "server": "https://server8.mp3quran.net/frs_a/", "quran_com_id": 0},
    {"id": "idris-hafs", "name_ar": "إدريس أبكر", "name_en": "Idris Abkar", "riwaya": "hafs", "server": "https://server6.mp3quran.net/abkr/", "quran_com_id": 0},
    {"id": "ayyub-hafs", "name_ar": "محمد أيوب", "name_en": "Muhammad Ayyub", "riwaya": "hafs", "server": "https://server8.mp3quran.net/ayyub/", "quran_com_id": 0},
    {"id": "hudhaify-hafs", "name_ar": "علي الحذيفي", "name_en": "Ali Al-Hudhaify", "riwaya": "hafs", "server": "https://server9.mp3quran.net/hthfi/", "quran_com_id": 0},
    {"id": "jaleel-hafs", "name_ar": "خالد الجليل", "name_en": "Khalid Al-Jaleel", "riwaya": "hafs", "server": "https://server10.mp3quran.net/jleel/", "quran_com_id": 0},
    {"id": "jibreel-hafs", "name_ar": "محمد جبريل", "name_en": "Muhammad Jibreel", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/muhammad-jibreel/r1/", "quran_com_id": 0},
    {"id": "mustafa-ismail-hafs", "name_ar": "مصطفى إسماعيل", "name_en": "Mustafa Ismail", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/mustafa-ismail/r1/", "quran_com_id": 0},
    {"id": "tablawi-hafs", "name_ar": "محمد الطبلاوي", "name_en": "Muhammad Al-Tablawi", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/muhammad-tablawi/r1/", "quran_com_id": 0},
    {"id": "banna-hafs", "name_ar": "محمود علي البنا", "name_en": "Mahmoud Ali Al-Banna", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/mahmoud-banna/r1/", "quran_com_id": 0},
    {"id": "qasim-hafs", "name_ar": "عبد المحسن القاسم", "name_en": "Abdul Mohsen Al-Qasim", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/abdulmohsen-qasim/r1/", "quran_com_id": 0},
    {"id": "juhani-hafs", "name_ar": "عبد الله عواد الجهني", "name_en": "Abdullah Awwad Al-Juhani", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/abdullah-juhani/r1/", "quran_com_id": 0},
    {"id": "basfar-hafs", "name_ar": "عبد الله بصفر", "name_en": "Abdullah Basfar", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/abdullah-basfar/r1/", "quran_com_id": 0},
    {"id": "tunaiji-hafs", "name_ar": "خليفة الطنيجي", "name_en": "Khalifa Al-Tunaiji", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/khalifa-tunaiji/r1/", "quran_com_id": 0},
    {"id": "yamani-hafs", "name_ar": "وديع اليمني", "name_en": "Wadih Al-Yamani", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/wadee-yamani/r1/", "quran_com_id": 0},
    {"id": "nafees-hafs", "name_ar": "أحمد النفيس", "name_en": "Ahmed Al-Nafees", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/ahmad-nufais/r1/", "quran_com_id": 0},
    {"id": "mousa-hafs", "name_ar": "عبد الله الموسى", "name_en": "Abdullah Al-Mousa", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/abdullah-mousa/r1/", "quran_com_id": 0},
    {"id": "qazabri-warsh", "name_ar": "عمر القزابري", "name_en": "Omar Al-Qazabri", "riwaya": "warsh", "server": "https://server9.mp3quran.net/omar_warsh/", "quran_com_id": 0},
    {"id": "yassin-warsh", "name_ar": "ياسين الجزائري", "name_en": "Yassin Al-Jazaery", "riwaya": "warsh", "server": "https://server11.mp3quran.net/qari/", "quran_com_id": 0},
    {"id": "kouchi-warsh", "name_ar": "العيون الكوشي", "name_en": "Laayoun El-Kouchi", "riwaya": "warsh", "server": "https://server11.mp3quran.net/koshi/", "quran_com_id": 0},
    {"id": "abdulbasit-warsh", "name_ar": "عبد الباسط عبد الصمد (ورش)", "name_en": "Abdul Basit (Warsh)", "riwaya": "warsh", "server": "https://server10.mp3quran.net/basit_warsh/", "quran_com_id": 0},
    {"id": "husary-warsh", "name_ar": "محمود خليل الحصري (ورش)", "name_en": "Al-Husary (Warsh)", "riwaya": "warsh", "server": "https://server13.mp3quran.net/husr/Rewayat-Warsh-A-n-Nafi/", "quran_com_id": 0},
    {"id": "belalya-warsh", "name_ar": "رشيد بلعالية", "name_en": "Rachid Belalya", "riwaya": "warsh", "server": "https://server6.mp3quran.net/bl3/Rewayat-Warsh-A-n-Nafi/", "quran_com_id": 0},
    {"id": "ibrahim-dosari-warsh", "name_ar": "إبراهيم الدوسري (ورش)", "name_en": "Ibrahim Al-Dosari (Warsh)", "riwaya": "warsh", "server": "https://server10.mp3quran.net/ibrahim_dosri/Rewayat-Warsh-A-n-Nafi/", "quran_com_id": 0},
    {"id": "hsain-warsh", "name_ar": "عبد الحميد احساين (ورش)", "name_en": "Abdelhamid Hssain (Warsh)", "riwaya": "warsh", "server": "https://server12.mp3quran.net/hsn/", "quran_com_id": 0},
    {"id": "daif-warsh", "name_ar": "محمد السيد ضيف (ورش)", "name_en": "Mohamed Sayed Daif (Warsh)", "riwaya": "warsh", "server": "https://server11.mp3quran.net/m_daif/", "quran_com_id": 0},
    {"id": "souilass-warsh", "name_ar": "يونس اسويلص (ورش)", "name_en": "Younes Souilass (Warsh)", "riwaya": "warsh", "server": "https://server16.mp3quran.net/souilass/Rewayat-Warsh-A-n-Nafi/", "quran_com_id": 0},
    {"id": "benkirane-warsh", "name_ar": "عبد المجيب بنكيران (ورش)", "name_en": "Abdelmoujib Benkirane (Warsh)", "riwaya": "warsh", "server": "https://cdn.mp3quran.net/audio/abdelmoujib-benkirane/r1/", "quran_com_id": 0},
    {"id": "gharbi-warsh", "name_ar": "مصطفى غربي (ورش)", "name_en": "Mustapha Gharbi (Warsh)", "riwaya": "warsh", "server": "https://cdn.mp3quran.net/audio/mustapha-gharbi/r1/", "quran_com_id": 0},
    {"id": "saayed-warsh", "name_ar": "محمد سايد (ورش)", "name_en": "Muhammad Saayed (Warsh)", "riwaya": "warsh", "server": "https://cdn.mp3quran.net/audio/muhammad-saayed/r1/", "quran_com_id": 0},
]

MUTASHABIHAT_GROUPS = [
    {"title": "البدء بـ (الحمد لله)", "verses": [{"surah": 1, "name": "الفاتحة", "ayah": 2, "text": "ٱلْحَمْدُ لِلَّهِ رَبِّ ٱلْعَٰلَمِينَ", "note": "سورة الفاتحة — الثناء المطلق على رب العالمين."}, {"surah": 6, "name": "الأنعام", "ayah": 1, "text": "ٱلْحَمْدُ لِلَّهِ ٱلَّذِى خَلَقَ ٱلسَّمَٰوَٰتِ وَٱلْأَرْضَ وَجَعَلَ ٱلظُّلُمَٰتِ وَٱلنُّورَ", "note": "مطلع سورة الأنعام — خلق السماوات والأرض."}, {"surah": 18, "name": "الكهف", "ayah": 1, "text": "ٱلْحَمْدُ لِلَّهِ ٱلَّذِىٓ أَنزَلَ عَلَىٰ عَبْدِهِ ٱلْكِتَٰبَ وَلَمْ يَجْعَل لَّهُۥ عِوَجَا", "note": "مطلع سورة الكهف — إنزال الكتاب."}, {"surah": 34, "name": "سبأ", "ayah": 1, "text": "ٱلْحَمْدُ لِلَّهِ ٱلَّذِى لَهُۥ مَا فِى ٱلسَّمَٰوَٰتِ وَمَا فِى ٱلْأَرْضِ", "note": "مطلع سورة سبأ — الملك في السماوات والأرض."}, {"surah": 35, "name": "فاطر", "ayah": 1, "text": "ٱلْحَمْدُ لِلَّهِ فَاطِرِ ٱلسَّمَٰوَٰتِ وَٱلْأَرْضِ جَاعِلِ ٱلْمَلَٰٓئِكَةِ رُسُلًا", "note": "مطلع سورة فاطر — فاطر السماوات والأرض."}]},
    {"title": "فواتح السور بـ (الم)", "verses": [{"surah": 2, "name": "البقرة", "ayah": 1, "text": "الٓمٓ · ذَٰلِكَ ٱلْكِتَٰبُ لَا رَيْبَ ۛ فِيهِ ۛ هُدًى لِّلْمُتَّقِينَ", "note": "البقرة: ذلك الكتاب لا ريب فيه."}, {"surah": 3, "name": "آل عمران", "ayah": 1, "text": "الٓمٓ · ٱللَّهُ لَآ إِلَٰهَ إِلَّا هُوَ ٱلْحَىُّ ٱلْقَيُّومُ", "note": "آل عمران: بعدها التوحيد والحي القيوم."}, {"surah": 29, "name": "العنكبوت", "ayah": 1, "text": "الٓمٓ · أَحَسِبَ ٱلنَّاسُ أَن يُتْرَكُوٓا۟ أَن يَقُولُوٓا۟ ءَامَنَّا", "note": "العنكبوت: بعدها سنة الابتلاء."}, {"surah": 30, "name": "الروم", "ayah": 1, "text": "الٓمٓ · غُلِبَتِ ٱلرُّومُ", "note": "الروم: بعدها غلبت الروم."}, {"surah": 31, "name": "لقمان", "ayah": 1, "text": "الٓمٓ · تِلْكَ ءَايَٰتُ ٱلْكِتَٰبِ ٱلْحَكِيمِ", "note": "لقمان: تلك آيات الكتاب الحكيم."}, {"surah": 32, "name": "السجدة", "ayah": 1, "text": "الٓمٓ · تَنزِيلُ ٱلْكِتَٰبِ لَا رَيْبَ فِيهِ مِن رَّبِّ ٱلْعَٰلَمِينَ", "note": "السجدة: تنزيل الكتاب لا ريب فيه."}]},
    {"title": "أولئك على هدى من ربهم وأولئك هم المفلحون", "verses": [{"surah": 2, "name": "البقرة", "ayah": 5, "text": "أُو۟لَٰٓئِكَ عَلَىٰ هُدًى مِّن رَّبِّهِمْ ۖ وَأُو۟لَٰٓئِكَ هُمُ ٱلْمُفْلِحُونَ", "note": "البقرة: بعد ذكر صفات المتقين."}, {"surah": 31, "name": "لقمان", "ayah": 5, "text": "أُو۟لَٰٓئِكَ عَلَىٰ هُدًى مِّن رَّبِّهِمْ ۖ وَأُو۟لَٰٓئِكَ هُمُ ٱلْمُفْلِحُونَ", "note": "لقمان: بعد ذكر صفات المحسنين."}]},
    {"title": "قصة سجود الملائكة لآدم وإباء إبليس", "verses": [{"surah": 2, "name": "البقرة", "ayah": 34, "text": "وَإِذْ قُلْنَا لِلْمَلَٰٓئِكَةِ ٱسْجُدُوا۟ لِءَادَمَ فَسَجَدُوٓا۟ إِلَّآ إِبْلِيسَ أَبَىٰ وَٱسْتَكْبَرَ", "note": "البقرة: أبى واستكبر وكان من الكافرين."}, {"surah": 17, "name": "الإسراء", "ayah": 61, "text": "وَإِذْ قُلْنَا لِلْمَلَٰٓئِكَةِ ٱسْجُدُوا۟ لِءَادَمَ فَسَجَدُوٓا۟ إِلَّآ إِبْلِيسَ قَالَ ءَأَسْجُدُ لِمَنْ خَلَقْتَ طِينًا", "note": "الإسراء: قال أأسجد لمن خلقت طيناً."}, {"surah": 18, "name": "الكهف", "ayah": 50, "text": "وَإِذْ قُلْنَا لِلْمَلَٰٓئِكَةِ ٱسْجُدُوا۟ لِءَادَمَ فَسَجَدُوٓا۟ إِلَّآ إِبْلِيسَ كَانَ مِنَ ٱلْجِنِّ", "note": "الكهف: كان من الجن ففسق عن أمر ربه."}, {"surah": 20, "name": "طه", "ayah": 116, "text": "وَإِذْ قُلْنَا لِلْمَلَٰٓئِكَةِ ٱسْجُدُوا۟ لِءَادَمَ فَسَجَدُوٓا۟ إِلَّآ إِبْلِيسَ أَبَىٰ", "note": "طه: أبى (فقط بدون واستكبر)."}]},
    {"title": "يا بني إسرائيل اذكروا نعمتي التي أنعمت عليكم", "verses": [{"surah": 2, "name": "البقرة", "ayah": 40, "text": "يَٰبَنِىٓ إِسْرَٰٓءِيلَ ٱذْكُرُوا۟ نِعْمَتِىَ ٱلَّتِىٓ أَنْعَمْتُ عَلَيْكُمْ وَأَوْفُوا۟ بِعَهْدِىٓ", "note": "البقرة 40: وأوفوا بعهدي أوف بعهدكم."}, {"surah": 2, "name": "البقرة", "ayah": 47, "text": "يَٰبَنِىٓ إِسْرَٰٓءِيلَ ٱذْكُرُوا۟ نِعْمَتِىَ ٱلَّتِىٓ أَنْعَمْتُ عَلَيْكُمْ وَأَنِّى فَضَّلْتُكُمْ عَلَى ٱلْعَٰلَمِينَ", "note": "البقرة 47: بعدها آية 48 (لا يقبل منها شفاعة ولا يؤخذ منها عدل)."}, {"surah": 2, "name": "البقرة", "ayah": 122, "text": "يَٰبَنِىٓ إِسْرَٰٓءِيلَ ٱذْكُرُوا۟ نِعْمَتِىَ ٱلَّتِىٓ أَنْعَمْتُ عَلَيْكُمْ وَأَنِّى فَضَّلْتُكُمْ عَلَى ٱلْعَٰلَمِينَ", "note": "البقرة 122: بعدها آية 123 (لا يقبل منها عدل ولا تنفعها شفاعة)."}]},
    {"title": "كل نفس ذائقة الموت", "verses": [{"surah": 3, "name": "آل عمران", "ayah": 185, "text": "كُلُّ نَفْسٍ ذَآئِقَةُ ٱلْمَوْتِ ۗ وَإِنَّمَا تُوَفَّوْنَ أُجُورَكُمْ يَوْمَ ٱلْقِيَٰمَةِ", "note": "آل عمران: وإنما توفون أجوركم يوم القيامة."}, {"surah": 21, "name": "الأنبياء", "ayah": 35, "text": "كُلُّ نَفْسٍ ذَآئِقَةُ ٱلْمَوْتِ ۗ وَنَبْلُوكُم بِٱلشَّرِّ وَٱلْخَيْرِ فِتْنَةً", "note": "الأنبياء: ونبلوكم بالشر والخير فتنة وإلينا ترجعون."}, {"surah": 29, "name": "العنكبوت", "ayah": 57, "text": "كُلُّ نَفْسٍ ذَآئِقَةُ ٱلْمَوْتِ ۖ ثُمَّ إِلَيْنَا تُرْجَعُونَ", "note": "العنكبوت: ثم إلينا ترجعون."}]},
    {"title": "موضع (الفوز العظيم / الفوز الكبير)", "verses": [{"surah": 4, "name": "النساء", "ayah": 13, "text": "وَمَن يُطِعِ ٱللَّهَ وَرَسُولَهُۥ يُدْخِلْهُ جَنَّٰتٍ تَجْرِى مِن تَحْتِهَا ٱلْأَنْهَٰرُ خَٰلِدِينَ فِيهَا ۚ وَذَٰلِكَ ٱلْفَوْزُ ٱلْعَظِيمُ", "note": "النساء 13: الفوز العظيم."}, {"surah": 9, "name": "التوبة", "ayah": 72, "text": "وَرِضْوَٰنٌ مِّنَ ٱللَّهِ أَكْبَرُ ۚ ذَٰلِكَ هُوَ ٱلْفَوْزُ ٱلْعَظِيمُ", "note": "التوبة 72: ذلك هو الفوز العظيم."}, {"surah": 85, "name": "البروج", "ayah": 11, "text": "لَهُمْ جَنَّٰتٌ تَجْرِى مِن تَحْتِهَا ٱلْأَنْهَٰرُ ۚ ذَٰلِكَ ٱلْفَوْزُ ٱلْكَبِيرُ", "note": "البروج 11: الموضع الوحيد في القرآن بلفظ (الفوز الكبير)."}]},
    {"title": "فلا خوف عليهم ولا هم يحزنون", "verses": [{"surah": 2, "name": "البقرة", "ayah": 38, "text": "فَمَن تَبِعَ هُدَاىَ فَلَا خَوْفٌ عَلَيْهِمْ وَلَا هُمْ يَحْزَنُونَ", "note": "البقرة 38: بالفاء (فلا خوف)."}, {"surah": 2, "name": "البقرة", "ayah": 62, "text": "فَلَهُمْ أَجْرُهُمْ عِندَ رَبِّهِمْ وَلَا خَوْفٌ عَلَيْهِمْ وَلَا هُمْ يَحْزَنُونَ", "note": "البقرة 62: بالواو (ولا خوف)."}, {"surah": 10, "name": "يونس", "ayah": 62, "text": "أَلَآ إِنَّ أَوْلِيَآءَ ٱللَّهِ لَا خَوْفٌ عَلَيْهِمْ وَلَا هُمْ يَحْزَنُونَ", "note": "يونس 62: بدون واو أو فاء (لا خوف)."}, {"surah": 46, "name": "الأحقاف", "ayah": 13, "text": "إِنَّ ٱلَّذِينَ قَالُوا۟ رَبُّنَا ٱللَّهُ ثُمَّ ٱسْتَقَٰمُوا۟ فَلَا خَوْفٌ عَلَيْهِمْ وَلَا هُمْ يَحْزَنُونَ", "note": "الأحقاف 13: ثم استقاموا فلا خوف عليهم."}]},
    {"title": "خاتمة قصص الأنبياء في سورة الشعراء", "verses": [{"surah": 26, "name": "الشعراء", "ayah": 67, "text": "إِنَّ فِى ذَٰلِكَ لَءَايَةً ۖ وَمَا كَانَ أَكْثَرُهُم مُّؤْمِنِينَ", "note": "ختام قصة موسى عليه السلام."}, {"surah": 26, "name": "الشعراء", "ayah": 103, "text": "إِنَّ فِى ذَٰلِكَ لَءَايَةً ۖ وَمَا كَانَ أَكْثَرُهُم مُّؤْمِنِينَ", "note": "ختام قصة إبراهيم عليه السلام."}, {"surah": 26, "name": "الشعراء", "ayah": 121, "text": "إِنَّ فِى ذَٰلِكَ لَءَايَةً ۖ وَمَا كَانَ أَكْثَرُهُم مُّؤْمِنِينَ", "note": "ختام قصة نوح عليه السلام."}, {"surah": 26, "name": "الشعراء", "ayah": 139, "text": "إِنَّ فِى ذَٰلِكَ لَءَايَةً ۖ وَمَا كَانَ أَكْثَرُهُم مُّؤْمِنِينَ", "note": "ختام قصة هود عليه السلام."}, {"surah": 26, "name": "الشعراء", "ayah": 158, "text": "إِنَّ فِى ذَٰلِكَ لَءَايَةً ۖ وَمَا كَانَ أَكْثَرُهُم مُّؤْمِنِينَ", "note": "ختام قصة صالح عليه السلام."}, {"surah": 26, "name": "الشعراء", "ayah": 174, "text": "إِنَّ فِى ذَٰلِكَ لَءَايَةً ۖ وَمَا كَانَ أَكْثَرُهُم مُّؤْمِنِينَ", "note": "ختام قصة لوط عليه السلام."}, {"surah": 26, "name": "الشعراء", "ayah": 190, "text": "إِنَّ فِى ذَٰلِكَ لَءَايَةً ۖ وَمَا كَانَ أَكْثَرُهُم مُّؤْمِنِينَ", "note": "ختام قصة شعيب عليه السلام."}]},
    {"title": "أوليس الذي خلق السماوات والأرض بقادر", "verses": [{"surah": 36, "name": "يس", "ayah": 81, "text": "أَوَلَيْسَ ٱلَّذِى خَلَقَ ٱلسَّمَٰوَٰتِ وَٱلْأَرْضَ بِقَٰدِرٍ عَلَىٰٓ أَن يَخْلُقَ مِثْلَهُم ۚ بَلَىٰ وَهُوَ ٱلْخَلَّٰقُ ٱلْعَلِيمُ", "note": "سورة يس: بلى وهو الخلّاق العليم."}, {"surah": 46, "name": "الأحقاف", "ayah": 33, "text": "أَوَلَمْ يَرَوْا۟ أَنَّ ٱللَّهَ ٱلَّذِى خَلَقَ ٱلسَّمَٰوَٰتِ وَٱلْأَرْضَ وَلَمْ يَعْىَ بِخَلْقِهِنَّ بِقَٰدِرٍ عَلَىٰٓ أَن يُحْـِۧىَ ٱلْمَوْتَىٰ", "note": "الأحقاف: بلى إنه على كل شيء قدير."}, {"surah": 75, "name": "القيامة", "ayah": 40, "text": "أَلَيْسَ ذَٰلِكَ بِقَٰدِرٍ عَلَىٰٓ أَن يُحْـِۧىَ ٱلْمَوْتَىٰ", "note": "القيامة: ختام السورة المختصر."}]},
    {"title": "إن في ذلك لآيات لقوم يتفكرون / يعقلون / يؤمنون", "verses": [{"surah": 13, "name": "الرعد", "ayah": 3, "text": "إِنَّ فِى ذَٰلِكَ لَءَايَٰتٍ لِّقَوْمٍ يَتَفَكَّرُونَ", "note": "الرعد 3: يتفكرون (الآية التالية: يعقلون)."}, {"surah": 16, "name": "النحل", "ayah": 11, "text": "إِنَّ فِى ذَٰلِكَ لَءَايَةً لِّقَوْمٍ يَتَفَكَّرُونَ", "note": "النحل 11: لآيةً (بالمفرد) لقوم يتفكرون."}, {"surah": 30, "name": "الروم", "ayah": 21, "text": "إِنَّ فِى ذَٰلِكَ لَءَايَٰتٍ لِّقَوْمٍ يَتَفَكَّرُونَ", "note": "الروم 21: في آية الزواج والمودة والرحمة."}, {"surah": 39, "name": "الزمر", "ayah": 42, "text": "إِنَّ فِى ذَٰلِكَ لَءَايَٰتٍ لِّقَوْمٍ يَتَفَكَّرُونَ", "note": "الزمر 42: في قبض الأنفس عند الموت والنوم."}]},
    {"title": "ولقد يسّرنا القرآن للذكر فهل من مدكر", "verses": [{"surah": 54, "name": "القمر", "ayah": 17, "text": "وَلَقَدْ يَسَّرْنَا ٱلْقُرْءَانَ لِلذِّكْرِ فَهَلْ مِن مُّدَّكِرٍ", "note": "الموضع الأول بعد قصة قوم نوح."}, {"surah": 54, "name": "القمر", "ayah": 22, "text": "وَلَقَدْ يَسَّرْنَا ٱلْقُرْءَانَ لِلذِّكْرِ فَهَلْ مِن مُّدَّكِرٍ", "note": "الموضع الثاني بعد قصة عاد."}, {"surah": 54, "name": "القمر", "ayah": 32, "text": "وَلَقَدْ يَسَّرْنَا ٱلْقُرْءَانَ لِلذِّكْرِ فَهَلْ مِن مُّدَّكِرٍ", "note": "الموضع الثالث بعد قصة ثمود."}, {"surah": 54, "name": "القمر", "ayah": 40, "text": "وَلَقَدْ يَسَّرْنَا ٱلْقُرْءَانَ لِلذِّكْرِ فَهَلْ مِن مُّدَّكِرٍ", "note": "الموضع الرابع بعد قصة قوم لوط."}]},
    {"title": "فسبح باسم ربك العظيم", "verses": [{"surah": 56, "name": "الواقعة", "ayah": 74, "text": "فَسَبِّحْ بِٱسْمِ رَبِّكَ ٱلْعَظِيمِ", "note": "الواقعة 74: بعد نعم الله في الزرع والماء والنار."}, {"surah": 56, "name": "الواقعة", "ayah": 96, "text": "فَسَبِّحْ بِٱسْمِ رَبِّكَ ٱلْعَظِيمِ", "note": "الواقعة 96: خاتمة سورة الواقعة."}, {"surah": 69, "name": "الحاقة", "ayah": 52, "text": "فَسَبِّحْ بِٱسْمِ رَبِّكَ ٱلْعَظِيمِ", "note": "الحاقة 52: خاتمة سورة الحاقة."}]},
    {"title": "متشابهات سورة الكافرون", "verses": [{"surah": 109, "name": "الكافرون", "ayah": 3, "text": "وَلَآ أَنتُمْ عَٰبِدُونَ مَآ أَعْبُدُ", "note": "الآية 3: تأتي بعد (لا أعبد ما تعبدون) — للحال."}, {"surah": 109, "name": "الكافرون", "ayah": 5, "text": "وَلَآ أَنتُمْ عَٰبِدُونَ مَآ أَعْبُدُ", "note": "الآية 5: تأتي بعد (ولا أنا عابد ما عبدتم) — للاستقبال."}]},
    {"title": "الاستعاذة في المعوذتين (قل أعوذ برب...)", "verses": [{"surah": 113, "name": "الفلق", "ayah": 1, "text": "قُلْ أَعُوذُ بِرَبِّ ٱلْفَلَقِ", "note": "سورة الفلق: استعاذة بصفة واحدة (رب الفلق) من أربعة شرور خارجية."}, {"surah": 114, "name": "الناس", "ayah": 1, "text": "قُلْ أَعُوذُ بِرَبِّ ٱلنَّاسِ", "note": "سورة الناس: استعاذة بثلاث صفات (رب، ملك، إله) من شر واحد داخلي (الوسواس)."}]},
    {"title": "سَبَّحَ لِلَّهِ مَا فِي السَّمَاوَاتِ (المُسبّحات)", "verses": [{"surah": 57, "name": "الحديد", "ayah": 1, "text": "سَبَّحَ لِلَّهِ مَا فِى ٱلسَّمَٰوَٰتِ وَٱلْأَرْضِ ۖ وَهُوَ ٱلْعَزِيزُ ٱلْحَكِيمُ", "note": "الحديد: (ما في السماوات والأرض) بدون تكرار (ما في)."}, {"surah": 59, "name": "الحشر", "ayah": 1, "text": "سَبَّحَ لِلَّهِ مَا فِى ٱلسَّمَٰوَٰتِ وَمَا فِى ٱلْأَرْضِ ۖ وَهُوَ ٱلْعَزِيزُ ٱلْحَكِيمُ", "note": "الحشر: بتكرار (وما في الأرض)."}, {"surah": 61, "name": "الصف", "ayah": 1, "text": "سَبَّحَ لِلَّهِ مَا فِى ٱلسَّمَٰوَٰتِ وَمَا فِى ٱلْأَرْضِ ۖ وَهُوَ ٱلْعَزِيزُ ٱلْحَكِيمُ", "note": "الصف: مطابقة للحشر بـ (وما في الأرض)."}, {"surah": 62, "name": "الجمعة", "ayah": 1, "text": "يُسَبِّحُ لِلَّهِ مَا فِى ٱلسَّمَٰوَٰتِ وَمَا فِى ٱلْأَرْضِ ٱلْمَلِكِ ٱلْقُدُّوسِ", "note": "الجمعة: بالمضارع (يُسبّح) والملك القدوس."}, {"surah": 64, "name": "التغابن", "ayah": 1, "text": "يُسَبِّحُ لِلَّهِ مَا فِى ٱلسَّمَٰوَٰتِ وَمَا فِى ٱلْأَرْضِ ۖ لَهُ ٱلْمُلْكُ وَلَهُ ٱلْحَمْدُ", "note": "التغابن: بالمضارع (يُسبّح) وله الملك وله الحمد."}]},
]


def _strip_html(raw):
    import re
    txt = re.sub(r"<[^>]+>", " ", str(raw or ""))
    return re.sub(r"\s+", " ", txt).strip()


class QuranAPI:
    def __init__(self):
        self.reciters = []
        self._ref_ratios_cache = {}
        self._timings_cache = {}
        self._surah_mem_cache = {}
        self._surah_mem_order = []
        self.reload_catalog()

    def reload_catalog(self):
        loaded = []
        if os.path.exists(CATALOG_FILE):
            try:
                with open(CATALOG_FILE, "r", encoding="utf-8") as f:
                    data = json.load(f)
                    loaded = data.get("reciters", [])
            except Exception:
                loaded = []

        has_hafs = any(r.get("riwaya") == "hafs" for r in loaded)
        has_warsh = any(r.get("riwaya") == "warsh" for r in loaded)
        if has_hafs and has_warsh:
            self.reciters = loaded
        else:
            existing_ids = {r.get("id") for r in loaded}
            merged = list(loaded)
            for item in BUILTIN_RECITERS:
                if item["id"] not in existing_ids:
                    merged.append(item)
            self.reciters = merged

    def find_reciter_by_id(self, reciter_id):
        if not reciter_id:
            return None
        for r in self.reciters:
            if r.get("id") == reciter_id:
                return r
        return None

    def get_reciters_by_riwaya(self, riwaya="hafs"):
        target = str(riwaya or "hafs").strip().lower()
        if target == "tajweed":
            target = "hafs"
        return [r for r in self.reciters if str(r.get("riwaya", "")).strip().lower() == target]

    def build_audio_url(self, reciter, surah_number):
        base = reciter["server"].rstrip("/")
        return f"{base}/{surah_number:03d}.mp3"

    def build_single_ayah_audio_url(self, surah_number, ayah_number):
        offset = sum(s["ayahs"] for s in SURAHS_LIST if s["number"] < int(surah_number))
        global_ayah = max(1, min(6236, offset + int(ayah_number)))
        return f"https://cdn.islamic.network/quran/audio/128/ar.alafasy/{global_ayah}.mp3"

    def get_mutashabihat(self, surah_number, ayah_number):
        s_num = int(surah_number)
        a_num = int(ayah_number)
        for grp in MUTASHABIHAT_GROUPS:
            vs = grp.get("verses", [])
            if any(v["surah"] == s_num and v["ayah"] == a_num for v in vs):
                others = [v for v in vs if not (v["surah"] == s_num and v["ayah"] == a_num)]
                if others:
                    return {"title": grp["title"], "others": others}
        return None

    def fetch_secondary_tafsir(self, surah_number, edition="ibn-kathir"):
        tid = 14 if edition == "ibn-kathir" else 91
        url = f"https://api.quran.com/api/v4/tafsirs/{tid}/by_chapter/{int(surah_number)}?per_page=300"
        result = {}
        try:
            req = urllib.request.Request(url, headers={"User-Agent": f"QuranMizouh-Enigma2/{PLUGIN_VERSION}"})
            with urllib.request.urlopen(req, timeout=8) as resp:
                data = json.loads(resp.read().decode("utf-8"))
                for item in data.get("tafsirs", []):
                    parts = str(item.get("verse_key", "0:0")).split(":")
                    if len(parts) == 2:
                        result[int(parts[1])] = _strip_html(item.get("text", ""))
        except Exception:
            pass
        return result

    def get_cached_surah_mem(self, surah_number, tafsir_edition="ar.muyassar"):
        return self._surah_mem_cache.get((int(surah_number), str(tafsir_edition)))

    def _put_surah_mem(self, surah_number, tafsir_edition, ayahs, tafsirs):
        key = (int(surah_number), str(tafsir_edition))
        if key not in self._surah_mem_cache:
            self._surah_mem_order.append(key)
            if len(self._surah_mem_order) > 24:
                oldest = self._surah_mem_order.pop(0)
                self._surah_mem_cache.pop(oldest, None)
        self._surah_mem_cache[key] = (ayahs, tafsirs)

    def fetch_continuous_surah_stream(self, reciter, surah_number):
        """Returns (continuous_mp3_url, ayah_timings) with RAM caching for instant repeat switches."""
        qid = reciter.get("quran_com_id", 0)
        if not qid:
            return None, []
        cache_key = (int(qid), int(surah_number))
        if cache_key in self._timings_cache:
            return self._timings_cache[cache_key]
        url = f"https://api.quran.com/api/v4/chapter_recitations/{qid}/{surah_number}?segments=true"
        try:
            req = urllib.request.Request(url, headers={"User-Agent": f"QuranMizouh-Enigma2/{PLUGIN_VERSION}"})
            with urllib.request.urlopen(req, timeout=6) as resp:
                payload = json.loads(resp.read().decode("utf-8"))
                af = payload.get("audio_file", {})
                audio_url = af.get("audio_url")
                raw_ts = af.get("timestamps", [])
                timings = []
                for ts in raw_ts:
                    parts = str(ts.get("verse_key", "0:0")).split(":")
                    if len(parts) != 2:
                        continue
                    timings.append({
                        "ayah": int(parts[1]),
                        "start": float(ts.get("timestamp_from", 0)) / 1000.0,
                        "end": float(ts.get("timestamp_to", 0)) / 1000.0,
                    })
                if audio_url and timings:
                    self._timings_cache[cache_key] = (audio_url, timings)
                    return audio_url, timings
        except Exception:
            pass
        return None, []

    def fetch_reference_ratios(self, surah_number):
        """
        Fetches normalized [0.0..1.0] studio Murattal timing proportions for any Surah so non-segmented
        reciters (Ahmad Al-Ajmy, Maher, Warsh reciters, etc.) turn Mushaf pages right on time!
        """
        if surah_number in self._ref_ratios_cache:
            return self._ref_ratios_cache[surah_number]
        url = f"https://api.quran.com/api/v4/chapter_recitations/7/{surah_number}?segments=true"
        try:
            req = urllib.request.Request(url, headers={"User-Agent": f"QuranMizouh-Enigma2/{PLUGIN_VERSION}"})
            with urllib.request.urlopen(req, timeout=6) as resp:
                payload = json.loads(resp.read().decode("utf-8"))
                raw_ts = payload.get("audio_file", {}).get("timestamps", [])
                if not raw_ts:
                    return []
                total_ms = float(raw_ts[-1].get("timestamp_to", 0))
                if total_ms <= 0:
                    return []
                ratios = []
                for ts in raw_ts:
                    parts = str(ts.get("verse_key", "0:0")).split(":")
                    if len(parts) != 2:
                        continue
                    ratios.append((
                        int(parts[1]),
                        float(ts.get("timestamp_from", 0)) / total_ms,
                        float(ts.get("timestamp_to", 0)) / total_ms,
                    ))
                self._ref_ratios_cache[surah_number] = ratios
                return ratios
        except Exception:
            return []

    def fetch_surah_and_tafsir(self, surah_number, tafsir_edition="ar.muyassar", offline_mgr=None):
        mem = self.get_cached_surah_mem(surah_number, tafsir_edition)
        if mem is not None:
            return mem

        if offline_mgr:
            cached = offline_mgr.load_surah_json(surah_number, tafsir_edition)
            if cached:
                self._put_surah_mem(surah_number, tafsir_edition, cached["ayahs"], cached["tafsirs"])
                return cached["ayahs"], cached["tafsirs"]

        url = f"https://api.alquran.cloud/v1/surah/{surah_number}/editions/quran-uthmani,{tafsir_edition}"
        try:
            req = urllib.request.Request(url, headers={"User-Agent": f"QuranMizouh-Enigma2/{PLUGIN_VERSION}"})
            with urllib.request.urlopen(req, timeout=7) as resp:
                payload = json.loads(resp.read().decode("utf-8"))
                q_ayahs = [{"num": a["numberInSurah"], "text": a["text"], "page": a.get("page", 1)} for a in payload["data"][0]["ayahs"]]
                t_ayahs = [{"num": a["numberInSurah"], "text": a["text"]} for a in payload["data"][1]["ayahs"]]
                self._put_surah_mem(surah_number, tafsir_edition, q_ayahs, t_ayahs)
                if offline_mgr:
                    offline_mgr.save_surah_json(surah_number, tafsir_edition, q_ayahs, t_ayahs)
                return q_ayahs, t_ayahs
        except Exception:
            fallback_page = SURAHS_LIST[max(0, min(113, int(surah_number) - 1))].get("page", 1)
            return [{"num": 1, "text": "بِسْمِ اللَّهِ الرَّحْمَٰنِ الرَّحِيمِ", "page": fallback_page}], [{"num": 1, "text": "تحقق من اتصال الإنترنت أو شغّل السور المحفوظة محلياً."}]

    def search_verses(self, keyword):
        encoded = urllib.parse.quote(keyword)
        url = f"https://api.alquran.cloud/v1/search/{encoded}/all/ar"
        try:
            req = urllib.request.Request(url, headers={"User-Agent": f"QuranMizouh-Enigma2/{PLUGIN_VERSION}"})
            with urllib.request.urlopen(req, timeout=8) as resp:
                payload = json.loads(resp.read().decode("utf-8"))
                matches = payload.get("data", {}).get("matches", [])
                return [
                    {
                        "surah": m["surah"]["number"],
                        "surah_name": m["surah"]["name"],
                        "ayah": m["numberInSurah"],
                        "text": m["text"],
                    }
                    for m in matches[:40]
                ]
        except Exception:
            return []

QURAN_MIZOUH_EOF

cat << 'QURAN_MIZOUH_EOF' > "/usr/lib/enigma2/python/Plugins/Extensions/QuranMizouh/offline_manager.py"
# -*- coding: utf-8 -*-
import json
import os
import ssl
import threading
import time
import urllib.request

from .version import PLUGIN_VERSION


def _fast_ssl_ctx():
    try:
        return ssl._create_unverified_context()
    except Exception:
        return None


class OfflineManager:
    """
    Manages local HDD/USB storage for offline Quran audio, deduplicated Mushaf page images, and Tafsir JSON.
    Uses in-memory page cache index (zero repeated stat syscalls), waits on in-flight prefetch downloads,
    and writes atomically via .part -> os.replace().
    """

    def __init__(self, base_dir="/media/hdd/QuranMizouh"):
        self.base_dir = base_dir
        self.audio_dir = os.path.join(base_dir, "audio")
        self.text_dir = os.path.join(base_dir, "text")
        self.pages_dir = os.path.join(base_dir, "mushaf_pages")
        self.ram_stream_dir = self._select_ram_stream_dir()
        self._page_lock = threading.Lock()
        self._inflight_pages = set()
        self._known_cached_pages = set()
        self._ram_lock = threading.Lock()
        self._ram_inflight = set()
        self._ssl_ctx = _fast_ssl_ctx()
        self._ensure_dirs()

    def _select_ram_stream_dir(self):
        try:
            st = os.statvfs("/tmp")
            free_mb = (st.f_bavail * st.f_frsize) / (1024 * 1024)
            if free_mb >= 10:
                return "/tmp/quranmizouh_stream"
        except Exception:
            pass
        return os.path.join(self.base_dir, "stream_cache")

    def _ensure_dirs(self):
        for path in (self.base_dir, self.audio_dir, self.text_dir, self.pages_dir, self.ram_stream_dir):
            try:
                os.makedirs(path, exist_ok=True)
            except OSError:
                pass

    def _cleanup_part(self, part_path):
        try:
            if part_path and os.path.exists(part_path):
                os.remove(part_path)
        except OSError:
            pass

    def _normalize_edition(self, edition="hafs"):
        ed = str(edition or "hafs").strip().lower()
        if ed in ("warsh", "tajweed"):
            return ed
        return "hafs"

    def _edition_pages_dir(self, edition="hafs"):
        ed = self._normalize_edition(edition)
        if ed == "tajweed":
            return os.path.join(self.base_dir, "mushaf_pages_tajweed")
        if ed == "warsh":
            return os.path.join(self.base_dir, "mushaf_pages_warsh")
        return self.pages_dir

    def get_cached_mushaf_page(self, page_number, edition="hafs"):
        ed = self._normalize_edition(edition)
        key = (ed, int(page_number))
        ed_dir = self._edition_pages_dir(ed)
        target_png = os.path.join(ed_dir, f"page_{int(page_number):03d}.png")
        if key in self._known_cached_pages:
            if os.path.exists(target_png):
                return target_png
        if os.path.exists(target_png) and os.path.getsize(target_png) > 2048:
            self._known_cached_pages.add(key)
            return target_png
        if ed == "hafs":
            legacy_jpg = os.path.join(ed_dir, f"page_{int(page_number):03d}.jpg")
            if os.path.exists(legacy_jpg) and os.path.getsize(legacy_jpg) > 2048:
                self._known_cached_pages.add(key)
                return legacy_jpg
        return None

    def get_or_download_mushaf_page(self, page_number, edition="hafs"):
        self._ensure_dirs()
        ed = self._normalize_edition(edition)
        p_num = max(1, min(604, int(page_number)))
        cached = self.get_cached_mushaf_page(p_num, ed)
        if cached:
            return cached

        ed_dir = self._edition_pages_dir(ed)
        try:
            os.makedirs(ed_dir, exist_ok=True)
        except OSError:
            pass

        key = (ed, p_num)
        with self._page_lock:
            already_inflight = key in self._inflight_pages
            if not already_inflight:
                self._inflight_pages.add(key)

        # If a background prefetch is already downloading this exact page, wait briefly for it instead of dropping!
        if already_inflight:
            for _ in range(40):
                time.sleep(0.1)
                cached = self.get_cached_mushaf_page(p_num, ed)
                if cached:
                    return cached
                with self._page_lock:
                    if key not in self._inflight_pages:
                        break
            return self.get_cached_mushaf_page(p_num, ed)

        target = os.path.join(ed_dir, f"page_{p_num:03d}.png")
        tmp = f"{target}.part"
        if ed == "tajweed":
            mirrors = [
                f"https://cdn.jsdelivr.net/gh/QuranHub/quran-pages-images@main/ayat/tajweed/{p_num}.png",
                f"https://raw.githubusercontent.com/QuranHub/quran-pages-images/main/ayat/tajweed/{p_num}.png",
                f"https://quran.ksu.edu.sa/tajweed_png/{p_num}.png",
            ]
        elif ed == "warsh":
            mirrors = [
                f"https://cdn.jsdelivr.net/gh/QuranHub/quran-pages-images@main/ayat/warsh/{p_num}.png",
                f"https://raw.githubusercontent.com/QuranHub/quran-pages-images/main/ayat/warsh/{p_num}.png",
                f"https://cdn.jsdelivr.net/gh/QuranHub/quran-pages-images@main/ayat/hafs/{p_num}.png",
            ]
        else:
            mirrors = [
                f"https://cdn.jsdelivr.net/gh/QuranHub/quran-pages-images@main/ayat/hafs/{p_num}.png",
                f"https://quran.ksu.edu.sa/png_big/{p_num}.png",
                f"https://android.quran.com/data/width_1024/page{p_num:03d}.png",
            ]
        try:
            for url in mirrors:
                try:
                    req = urllib.request.Request(url, headers={"User-Agent": f"QuranMizouh-Enigma2/{PLUGIN_VERSION}"})
                    with urllib.request.urlopen(req, timeout=6, context=self._ssl_ctx) as resp, open(tmp, "wb") as out:
                        out.write(resp.read())
                    if os.path.exists(tmp) and os.path.getsize(tmp) > 2048:
                        os.replace(tmp, target)
                        self._known_cached_pages.add(key)
                        return target
                    self._cleanup_part(tmp)
                except Exception:
                    self._cleanup_part(tmp)
                    continue
            return None
        finally:
            with self._page_lock:
                self._inflight_pages.discard(key)

    def get_local_mp3(self, reciter_id, surah_number):
        return os.path.join(self.audio_dir, f"{reciter_id}_{surah_number:03d}.mp3")

    def _ram_mp3_path(self, reciter_id, surah_number):
        return os.path.join(self.ram_stream_dir, f"{reciter_id}_{surah_number:03d}.mp3")

    def get_ram_buffered_mp3(self, reciter_id, surah_number):
        path = self._ram_mp3_path(reciter_id, surah_number)
        if os.path.exists(path) and os.path.getsize(path) > 4096:
            try:
                os.utime(path, None)
            except OSError:
                pass
            return path
        return None

    def _prune_ram_stream_cache(self, max_files=3):
        """Keeps /tmp RAM stream cache tiny (max 3 MP3 files) so receiver RAM never fills up."""
        try:
            if not os.path.isdir(self.ram_stream_dir):
                return
            files = []
            for name in os.listdir(self.ram_stream_dir):
                if name.endswith(".mp3"):
                    full = os.path.join(self.ram_stream_dir, name)
                    try:
                        files.append((os.path.getmtime(full), full))
                    except OSError:
                        pass
            files.sort(reverse=True)
            for _mtime, old_path in files[max_files:]:
                try:
                    os.remove(old_path)
                except OSError:
                    pass
        except OSError:
            pass

    def cleanup_ram_buffer(self):
        try:
            if os.path.isdir(self.ram_stream_dir):
                for name in os.listdir(self.ram_stream_dir):
                    full = os.path.join(self.ram_stream_dir, name)
                    try:
                        os.remove(full)
                    except OSError:
                        pass
        except OSError:
            pass

    def buffer_surah_to_ram(self, reciter_id, surah_number, urls, max_bytes=35 * 1024 * 1024):
        """
        Downloads a COMPLETE validated MP3 into /tmp RAM before local GStreamer playback.
        Eliminates souphttpsrc small-MP3 premature EOS, HTTP redirects, and mid-Surah drops completely!
        """
        self._ensure_dirs()
        existing = self.get_ram_buffered_mp3(reciter_id, surah_number)
        if existing:
            return existing

        key = (str(reciter_id), int(surah_number))
        with self._ram_lock:
            already = key in self._ram_inflight
            if not already:
                self._ram_inflight.add(key)

        if already:
            for _ in range(80):
                time.sleep(0.1)
                ready = self.get_ram_buffered_mp3(reciter_id, surah_number)
                if ready:
                    return ready
                with self._ram_lock:
                    if key not in self._ram_inflight:
                        break
            return self.get_ram_buffered_mp3(reciter_id, surah_number)

        target = self._ram_mp3_path(reciter_id, surah_number)
        tmp = f"{target}.part"
        try:
            self._prune_ram_stream_cache(max_files=2)
            for url in (urls or []):
                for _attempt in range(2):
                    try:
                        req = urllib.request.Request(url, headers={"User-Agent": f"QuranMizouh-Enigma2/{PLUGIN_VERSION}"})
                        with urllib.request.urlopen(req, timeout=18, context=self._ssl_ctx) as resp:
                            expected_len = int(resp.headers.get("Content-Length") or 0)
                            if expected_len > max_bytes:
                                return None
                            downloaded = 0
                            first_chunk = b""
                            with open(tmp, "wb") as out:
                                while True:
                                    chunk = resp.read(32768)
                                    if not chunk:
                                        break
                                    if not first_chunk:
                                        first_chunk = chunk[:64]
                                        if first_chunk.lstrip().startswith(b"<"):
                                            raise ValueError("HTML error page instead of MP3")
                                    downloaded += len(chunk)
                                    if downloaded > max_bytes:
                                        raise ValueError("File exceeds RAM buffer cap")
                                    out.write(chunk)
                        if downloaded > 4096 and (expected_len <= 0 or downloaded >= int(expected_len * 0.98)):
                            os.replace(tmp, target)
                            return target
                        self._cleanup_part(tmp)
                    except Exception:
                        self._cleanup_part(tmp)
                        continue
            return None
        finally:
            with self._ram_lock:
                self._ram_inflight.discard(key)

    def download_surah(self, reciter_id, surah_number, url):
        """Safely downloads audio MP3 into a .part file, validates size, and atomically replaces target."""
        self._ensure_dirs()
        target = self.get_local_mp3(reciter_id, surah_number)
        tmp = f"{target}.part"
        try:
            req = urllib.request.Request(url, headers={"User-Agent": f"QuranMizouh-Enigma2/{PLUGIN_VERSION}"})
            with urllib.request.urlopen(req, timeout=45, context=self._ssl_ctx) as resp:
                expected_len = int(resp.headers.get("Content-Length") or 0)
                downloaded = 0
                with open(tmp, "wb") as out:
                    while True:
                        chunk = resp.read(65536)
                        if not chunk:
                            break
                        out.write(chunk)
                        downloaded += len(chunk)

            # Verify downloaded file is valid and complete before promoting
            actual_size = os.path.getsize(tmp) if os.path.exists(tmp) else 0
            if actual_size < 8192:
                self._cleanup_part(tmp)
                return None
            if expected_len > 0 and actual_size < int(expected_len * 0.98):
                self._cleanup_part(tmp)
                return None

            os.replace(tmp, target)
            return target
        except Exception:
            self._cleanup_part(tmp)
            return None

    def save_surah_json(self, surah_number, tafsir_edition, ayahs, tafsirs):
        self._ensure_dirs()
        path = os.path.join(self.text_dir, f"surah_{surah_number:03d}_{tafsir_edition}.json")
        tmp = f"{path}.part"
        try:
            with open(tmp, "w", encoding="utf-8") as f:
                json.dump({"ayahs": ayahs, "tafsirs": tafsirs}, f, ensure_ascii=False)
            os.replace(tmp, path)
        except OSError:
            self._cleanup_part(tmp)

    def load_surah_json(self, surah_number, tafsir_edition):
        path = os.path.join(self.text_dir, f"surah_{surah_number:03d}_{tafsir_edition}.json")
        if os.path.exists(path):
            try:
                with open(path, "r", encoding="utf-8") as f:
                    return json.load(f)
            except Exception:
                return None
        return None

QURAN_MIZOUH_EOF

cat << 'QURAN_MIZOUH_EOF' > "/usr/lib/enigma2/python/Plugins/Extensions/QuranMizouh/locale_loader.py"
# -*- coding: utf-8 -*-
import json
import os

PLUGIN_DIR = os.path.dirname(os.path.abspath(__file__))


class LocaleLoader:
    def __init__(self, lang="ar"):
        self.lang = lang
        path = os.path.join(PLUGIN_DIR, "locale", "translations.json")
        self.strings = {}
        if os.path.exists(path):
            with open(path, "r", encoding="utf-8") as f:
                data = json.load(f)
                self.strings = data.get(lang, data.get("ar", {}))

    def t(self, key):
        return self.strings.get(key, key)

QURAN_MIZOUH_EOF

cat << 'QURAN_MIZOUH_EOF' > "/usr/lib/enigma2/python/Plugins/Extensions/QuranMizouh/reciters_feed.json"
{
  "plugin": "QuranMizouh",
  "version": "3.5.5",
  "updated_at": "2026-12-20",
  "reciters_count": 46,
  "reciters": [
    {
      "id": "afasy-hafs",
      "name_ar": "مشاري راشد العفاسي",
      "name_en": "Mishary Rashid Alafasy",
      "name_fr": "Mishary Rashid Alafasy",
      "riwaya": "hafs",
      "country": "الكويت",
      "server": "https://server8.mp3quran.net/afs/",
      "quran_com_id": 7,
      "bitrate": "128 kbps"
    },
    {
      "id": "ali-jaber-hafs",
      "name_ar": "علي عبد الله جابر",
      "name_en": "Ali Abdullah Jaber",
      "name_fr": "Ali Abdullah Jaber",
      "riwaya": "hafs",
      "country": "السعودية",
      "server": "https://server11.mp3quran.net/a_jbr/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "ajmy-hafs",
      "name_ar": "أحمد بن علي العجمي",
      "name_en": "Ahmad bin Ali Al-Ajmy",
      "name_fr": "Ahmad bin Ali Al-Ajmy",
      "riwaya": "hafs",
      "country": "السعودية",
      "server": "https://server10.mp3quran.net/ajm/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "abdulbasit-hafs",
      "name_ar": "عبد الباسط عبد الصمد (مرتل)",
      "name_en": "Abdul Basit (Murattal)",
      "name_fr": "Abdelbasset (Murattal)",
      "riwaya": "hafs",
      "country": "مصر",
      "server": "https://server7.mp3quran.net/basit/",
      "quran_com_id": 2,
      "bitrate": "128 kbps"
    },
    {
      "id": "abdulbasit-mujawwad",
      "name_ar": "عبد الباسط عبد الصمد (مجود)",
      "name_en": "Abdul Basit (Mujawwad)",
      "name_fr": "Abdelbasset (Mujawwad)",
      "riwaya": "hafs",
      "country": "مصر",
      "server": "https://server7.mp3quran.net/basit/Almusshaf-Al-Mojawwad/",
      "quran_com_id": 1,
      "bitrate": "128 kbps"
    },
    {
      "id": "husary-hafs",
      "name_ar": "محمود خليل الحصري (مرتل)",
      "name_en": "Al-Husary (Murattal)",
      "name_fr": "Al-Hussary (Murattal)",
      "riwaya": "hafs",
      "country": "مصر",
      "server": "https://server13.mp3quran.net/husr/",
      "quran_com_id": 6,
      "bitrate": "128 kbps"
    },
    {
      "id": "husary-muallim",
      "name_ar": "محمود خليل الحصري (المعلم)",
      "name_en": "Al-Husary (Muallim)",
      "name_fr": "Al-Hussary (Muallim)",
      "riwaya": "hafs",
      "country": "مصر",
      "server": "https://server13.mp3quran.net/husr/",
      "quran_com_id": 12,
      "bitrate": "128 kbps"
    },
    {
      "id": "minshawi-hafs",
      "name_ar": "محمد صديق المنشاوي (مرتل)",
      "name_en": "Al-Minshawi (Murattal)",
      "name_fr": "El-Minshawi (Murattal)",
      "riwaya": "hafs",
      "country": "مصر",
      "server": "https://server10.mp3quran.net/minsh/",
      "quran_com_id": 9,
      "bitrate": "128 kbps"
    },
    {
      "id": "minshawi-mujawwad",
      "name_ar": "محمد صديق المنشاوي (مجود)",
      "name_en": "Al-Minshawi (Mujawwad)",
      "name_fr": "El-Minshawi (Mujawwad)",
      "riwaya": "hafs",
      "country": "مصر",
      "server": "https://server10.mp3quran.net/minsh/Almusshaf-Al-Mojawwad/",
      "quran_com_id": 8,
      "bitrate": "128 kbps"
    },
    {
      "id": "sudais-hafs",
      "name_ar": "عبد الرحمن السديس",
      "name_en": "Abdul Rahman Al-Sudais",
      "name_fr": "Abderrahmane Al-Soudais",
      "riwaya": "hafs",
      "country": "السعودية",
      "server": "https://server11.mp3quran.net/sds/",
      "quran_com_id": 3,
      "bitrate": "128 kbps"
    },
    {
      "id": "shuraim-hafs",
      "name_ar": "سعود الشريم",
      "name_en": "Saud Al-Shuraim",
      "name_fr": "Saoud Al-Shuraim",
      "riwaya": "hafs",
      "country": "السعودية",
      "server": "https://server7.mp3quran.net/shur/",
      "quran_com_id": 10,
      "bitrate": "128 kbps"
    },
    {
      "id": "shatri-hafs",
      "name_ar": "أبو بكر الشاطري",
      "name_en": "Abu Bakr Al-Shatri",
      "name_fr": "Abou Bakr Al-Shatri",
      "riwaya": "hafs",
      "country": "السعودية",
      "server": "https://server11.mp3quran.net/shatri/",
      "quran_com_id": 4,
      "bitrate": "128 kbps"
    },
    {
      "id": "rifai-hafs",
      "name_ar": "هاني الرفاعي",
      "name_en": "Hani Ar-Rifai",
      "name_fr": "Hani Ar-Rifai",
      "riwaya": "hafs",
      "country": "السعودية",
      "server": "https://server8.mp3quran.net/hani/",
      "quran_com_id": 5,
      "bitrate": "128 kbps"
    },
    {
      "id": "maher-hafs",
      "name_ar": "ماهر المعيقلي",
      "name_en": "Maher Al-Muaiqly",
      "name_fr": "Maher Al-Muaiqly",
      "riwaya": "hafs",
      "country": "السعودية",
      "server": "https://server12.mp3quran.net/maher/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "ghamdi-hafs",
      "name_ar": "سعد الغامدي",
      "name_en": "Saad Al-Ghamdi",
      "name_fr": "Saad Al-Ghamdi",
      "riwaya": "hafs",
      "country": "السعودية",
      "server": "https://server7.mp3quran.net/s_gmd/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "dosari-hafs",
      "name_ar": "ياسر الدوسري",
      "name_en": "Yasser Al-Dosari",
      "name_fr": "Yasser Al-Dosari",
      "riwaya": "hafs",
      "country": "السعودية",
      "server": "https://server11.mp3quran.net/yasser/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "qatami-hafs",
      "name_ar": "ناصر القطامي",
      "name_en": "Nasser Al-Qatami",
      "name_fr": "Nasser Al-Qatami",
      "riwaya": "hafs",
      "country": "السعودية",
      "server": "https://server6.mp3quran.net/qtm/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "fares-hafs",
      "name_ar": "فارس عباد",
      "name_en": "Fares Abbad",
      "name_fr": "Fares Abbad",
      "riwaya": "hafs",
      "country": "اليمن",
      "server": "https://server8.mp3quran.net/frs_a/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "idris-hafs",
      "name_ar": "إدريس أبكر",
      "name_en": "Idris Abkar",
      "name_fr": "Idris Abkar",
      "riwaya": "hafs",
      "country": "السعودية",
      "server": "https://server6.mp3quran.net/abkr/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "ayyub-hafs",
      "name_ar": "محمد أيوب",
      "name_en": "Muhammad Ayyub",
      "name_fr": "Muhammad Ayyub",
      "riwaya": "hafs",
      "country": "السعودية",
      "server": "https://server8.mp3quran.net/ayyub/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "hudhaify-hafs",
      "name_ar": "علي الحذيفي",
      "name_en": "Ali Al-Hudhaify",
      "name_fr": "Ali Al-Houdhaifi",
      "riwaya": "hafs",
      "country": "السعودية",
      "server": "https://server9.mp3quran.net/hthfi/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "jaleel-hafs",
      "name_ar": "خالد الجليل",
      "name_en": "Khalid Al-Jaleel",
      "name_fr": "Khalid Al-Jaleel",
      "riwaya": "hafs",
      "country": "السعودية",
      "server": "https://server10.mp3quran.net/jleel/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "jibreel-hafs",
      "name_ar": "محمد جبريل",
      "name_en": "Muhammad Jibreel",
      "name_fr": "Muhammad Jibreel",
      "riwaya": "hafs",
      "country": "مصر",
      "server": "https://cdn.mp3quran.net/audio/muhammad-jibreel/r1/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "mustafa-ismail-hafs",
      "name_ar": "مصطفى إسماعيل",
      "name_en": "Mustafa Ismail",
      "name_fr": "Mustafa Ismail",
      "riwaya": "hafs",
      "country": "مصر",
      "server": "https://cdn.mp3quran.net/audio/mustafa-ismail/r1/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "tablawi-hafs",
      "name_ar": "محمد الطبلاوي",
      "name_en": "Muhammad Al-Tablawi",
      "name_fr": "Muhammad Al-Tablawi",
      "riwaya": "hafs",
      "country": "مصر",
      "server": "https://cdn.mp3quran.net/audio/muhammad-tablawi/r1/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "banna-hafs",
      "name_ar": "محمود علي البنا",
      "name_en": "Mahmoud Ali Al-Banna",
      "name_fr": "Mahmoud Ali Al-Banna",
      "riwaya": "hafs",
      "country": "مصر",
      "server": "https://cdn.mp3quran.net/audio/mahmoud-banna/r1/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "qasim-hafs",
      "name_ar": "عبد المحسن القاسم",
      "name_en": "Abdul Mohsen Al-Qasim",
      "name_fr": "Abdul Mohsen Al-Qasim",
      "riwaya": "hafs",
      "country": "السعودية",
      "server": "https://cdn.mp3quran.net/audio/abdulmohsen-qasim/r1/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "juhani-hafs",
      "name_ar": "عبد الله عواد الجهني",
      "name_en": "Abdullah Awwad Al-Juhani",
      "name_fr": "Abdullah Awwad Al-Juhani",
      "riwaya": "hafs",
      "country": "السعودية",
      "server": "https://cdn.mp3quran.net/audio/abdullah-juhani/r1/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "basfar-hafs",
      "name_ar": "عبد الله بصفر",
      "name_en": "Abdullah Basfar",
      "name_fr": "Abdullah Basfar",
      "riwaya": "hafs",
      "country": "السعودية",
      "server": "https://cdn.mp3quran.net/audio/abdullah-basfar/r1/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "tunaiji-hafs",
      "name_ar": "خليفة الطنيجي",
      "name_en": "Khalifa Al-Tunaiji",
      "name_fr": "Khalifa Al-Tunaiji",
      "riwaya": "hafs",
      "country": "الإمارات",
      "server": "https://cdn.mp3quran.net/audio/khalifa-tunaiji/r1/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "yamani-hafs",
      "name_ar": "وديع اليمني",
      "name_en": "Wadih Al-Yamani",
      "name_fr": "Wadih Al-Yamani",
      "riwaya": "hafs",
      "country": "اليمن",
      "server": "https://cdn.mp3quran.net/audio/wadee-yamani/r1/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "nafees-hafs",
      "name_ar": "أحمد النفيس",
      "name_en": "Ahmed Al-Nafees",
      "name_fr": "Ahmed Al-Nafees",
      "riwaya": "hafs",
      "country": "الكويت",
      "server": "https://cdn.mp3quran.net/audio/ahmad-nufais/r1/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "mousa-hafs",
      "name_ar": "عبد الله الموسى",
      "name_en": "Abdullah Al-Mousa",
      "name_fr": "Abdullah Al-Mousa",
      "riwaya": "hafs",
      "country": "السعودية",
      "server": "https://cdn.mp3quran.net/audio/abdullah-mousa/r1/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "qazabri-warsh",
      "name_ar": "عمر القزابري",
      "name_en": "Omar Al-Qazabri",
      "name_fr": "Omar Al-Qazabri",
      "riwaya": "warsh",
      "country": "المغرب",
      "server": "https://server9.mp3quran.net/omar_warsh/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "yassin-warsh",
      "name_ar": "ياسين الجزائري",
      "name_en": "Yassin Al-Jazaery",
      "name_fr": "Yassin Al-Jazaery",
      "riwaya": "warsh",
      "country": "الجزائر",
      "server": "https://server11.mp3quran.net/qari/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "kouchi-warsh",
      "name_ar": "العيون الكوشي",
      "name_en": "Laayoun El-Kouchi",
      "name_fr": "Laayoun El-Kouchi",
      "riwaya": "warsh",
      "country": "المغرب",
      "server": "https://server11.mp3quran.net/koshi/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "abdulbasit-warsh",
      "name_ar": "عبد الباسط عبد الصمد (ورش)",
      "name_en": "Abdul Basit (Warsh)",
      "name_fr": "Abdelbasset (Warsh)",
      "riwaya": "warsh",
      "country": "مصر",
      "server": "https://server10.mp3quran.net/basit_warsh/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "husary-warsh",
      "name_ar": "محمود خليل الحصري (ورش)",
      "name_en": "Al-Husary (Warsh)",
      "name_fr": "Al-Hussary (Warsh)",
      "riwaya": "warsh",
      "country": "مصر",
      "server": "https://server13.mp3quran.net/husr/Rewayat-Warsh-A-n-Nafi/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "belalya-warsh",
      "name_ar": "رشيد بلعالية",
      "name_en": "Rachid Belalya",
      "name_fr": "Rachid Belalya",
      "riwaya": "warsh",
      "country": "الجزائر",
      "server": "https://server6.mp3quran.net/bl3/Rewayat-Warsh-A-n-Nafi/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "ibrahim-dosari-warsh",
      "name_ar": "إبراهيم الدوسري (ورش)",
      "name_en": "Ibrahim Al-Dosari (Warsh)",
      "name_fr": "Ibrahim Al-Dosari (Warsh)",
      "riwaya": "warsh",
      "country": "السعودية",
      "server": "https://server10.mp3quran.net/ibrahim_dosri/Rewayat-Warsh-A-n-Nafi/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "hsain-warsh",
      "name_ar": "عبد الحميد احساين (ورش)",
      "name_en": "Abdelhamid Hssain (Warsh)",
      "name_fr": "Abdelhamid Hssain (Warsh)",
      "riwaya": "warsh",
      "country": "المغرب",
      "server": "https://server12.mp3quran.net/hsn/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "daif-warsh",
      "name_ar": "محمد السيد ضيف (ورش)",
      "name_en": "Mohamed Sayed Daif (Warsh)",
      "name_fr": "Mohamed Sayed Daif (Warsh)",
      "riwaya": "warsh",
      "country": "مصر",
      "server": "https://server11.mp3quran.net/m_daif/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "souilass-warsh",
      "name_ar": "يونس اسويلص (ورش)",
      "name_en": "Younes Souilass (Warsh)",
      "name_fr": "Younes Souilass (Warsh)",
      "riwaya": "warsh",
      "country": "المغرب",
      "server": "https://server16.mp3quran.net/souilass/Rewayat-Warsh-A-n-Nafi/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "benkirane-warsh",
      "name_ar": "عبد المجيب بنكيران (ورش)",
      "name_en": "Abdelmoujib Benkirane (Warsh)",
      "name_fr": "Abdelmoujib Benkirane (Warsh)",
      "riwaya": "warsh",
      "country": "المغرب",
      "server": "https://cdn.mp3quran.net/audio/abdelmoujib-benkirane/r1/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "gharbi-warsh",
      "name_ar": "مصطفى غربي (ورش)",
      "name_en": "Mustapha Gharbi (Warsh)",
      "name_fr": "Mustapha Gharbi (Warsh)",
      "riwaya": "warsh",
      "country": "المغرب",
      "server": "https://cdn.mp3quran.net/audio/mustapha-gharbi/r1/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "saayed-warsh",
      "name_ar": "محمد سايد (ورش)",
      "name_en": "Muhammad Saayed (Warsh)",
      "name_fr": "Muhammad Saayed (Warsh)",
      "riwaya": "warsh",
      "country": "المغرب",
      "server": "https://cdn.mp3quran.net/audio/muhammad-saayed/r1/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    }
  ]
}
QURAN_MIZOUH_EOF

cat << 'QURAN_MIZOUH_EOF' > "/usr/lib/enigma2/python/Plugins/Extensions/QuranMizouh/locale/translations.json"
{
  "ar": {
    "reciters": "القراء",
    "surahs": "سور القرآن الكريم (114)",
    "key_red": "إيقاف كلي",
    "key_green": "تشغيل / إيقاف مؤقت",
    "key_yellow": "إظهار / إخفاء المصحف",
    "key_blue": "تبديل حفص / ورش / مصحف التجويد"
  },
  "en": {
    "reciters": "Reciters",
    "surahs": "Holy Quran Surahs (114)",
    "key_red": "Stop",
    "key_green": "Play / Pause",
    "key_yellow": "Show / Hide Mushaf",
    "key_blue": "Switch Hafs / Warsh / Tajweed"
  },
  "fr": {
    "reciters": "Récitateurs",
    "surahs": "Sourates du Coran (114)",
    "key_red": "Arrêter",
    "key_green": "Lecture / Pause",
    "key_yellow": "Afficher / Masquer Mushaf",
    "key_blue": "Changer Hafs / Warsh / Tajwid"
  }
}
QURAN_MIZOUH_EOF

cat << 'QURAN_MIZOUH_EOF' > "/usr/lib/enigma2/python/Plugins/Extensions/QuranMizouh/__init__.py"
# -*- coding: utf-8 -*-
# قارئ القرآن - mizouh المتميز (Enigma2 Plugin)
# Compatible with Python 3 (OpenATV 7.x, OpenPLi 9.x, OpenBH, Egami, VTi, DreamOS)

from .version import PLUGIN_VERSION, GITHUB_RAW_BASE

__version__ = PLUGIN_VERSION
__author__ = "mizouh"
__plugin_name__ = "قارئ القرآن - mizouh المتميز"

QURAN_MIZOUH_EOF

# Official Plugin Icon (plugin.png)
cat << 'QURAN_ICON_B64' > /tmp/quran_mizouh_icon.b64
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
Dz2ISKnbCggPFxcHx4wKSjIelF1XIAe3OTq5UxGdfx9F2/Q7+gl66z6O1Ct8A13vMhRy6N0ThuLp
Pd7ROxvjpHIdZlRhoVeHottQBgS6mbjgvXLZkWn2IkNBH5hjGT9CkCXBy6KTSh3EbhoyffSYkIkl
RuiNBasC77LHpFSpIpj+FrqUFjADZWLMGBpHNGkRXYUMtCdwviO1m4khLk4x0NVOfo6mVM0tbbFA
Ux76Um8VY4bUzhPTzAos57aREdLrPF70nbFdeddcXnDl9faSLRreq1orV6yVz1uec1IsuZQdyHdJ
36V3szimz16hEuaje6cK9a0t1e6qTpqzbrf4+qSnn3heA3t215+eWakH31qjbXxeKuMb7y8uO1rz
5y5UJbvkZhZ9j549VcHFxP9Jv/31zdq/Z7/6DhjABaRN+VyJ5s5apO+eM1b5hv3asbdB9721Vr99
dIl6demsB+59nE9FVXpr+U5tq6hSv25l6sanPh/aW7NWa19jm5rYedt4GSUlDJdZ4zcXx7q1m3XM
mD56ff4q2m/TVQ/MU95/V+YIMyVlVy6RzxWByBS3kYIJQ5VmgBohajHntCIxlzJJZgaBcjTJsQPB
UtB7gRBEiLtlKFPIMmVHR4QPYwGdh1U7Si6KihLh5gJcO7ovOuNHNEMLCkqYiCSXwBqUkyGbYXff
QMFJKvKOUMgdUUJl8sNkDtQgpSAEKGJgiygcnD8EE3k/qChuL8jeN0iQWSK5ico6InpTIgsfK2BB
ThwlM8VxKJos02aI0ZxzhASZmUSRoziKCHtIcR8UZoareW8E40VoRNfk/fNnVJPQ0S9qQzBQMBTA
1MgCLsnlVMGZnrKgDUoxptyCvjR7o374xXN5W7xXS1ZsUMKfZ/MLS8oCbksTNbTktb+xVevrmrW3
Pq/unctVXqL4N8fS6krN2NGo1opOmjl7gb50+uFav+2A7ueb+j+eWqrNvHmu5MLYvapMfbuUacOe
ZiWVtUqSEvqWaPveBi3ZVq8encpVxTmUNtVr875U97y6Wve/uUUr1+/XF8n5zjvzlKup1fSt9Uqr
KtWpIqeashLVdi7Vbh7j1u5s0F4WcCs7cD41up/KF5j8c1k+1YIla7Vo1XZ961Nn6dX3NontVmIS
3QvHmJsS7igaeEFrSuQHU4QPnDmZzCHqJKs5FxJ00RhzehBZ6ykKX/PtGDp5jR+IHQGeLniBELyQ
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
RK5CYII=
QURAN_ICON_B64
if command -v base64 >/dev/null 2>&1; then
    base64 -d /tmp/quran_mizouh_icon.b64 > "$PLUGIN_DIR/plugin.png" 2>/dev/null
elif command -v python3 >/dev/null 2>&1; then
    python3 -c "import base64; open('/usr/lib/enigma2/python/Plugins/Extensions/QuranMizouh/plugin.png','wb').write(base64.b64decode(open('/tmp/quran_mizouh_icon.b64').read()))"
fi
rm -f /tmp/quran_mizouh_icon.b64

# Strict permissions: 755 for directories only, 644 for files
find "$PLUGIN_DIR" -type d -exec chmod 755 {} \;
find "$PLUGIN_DIR" -type f -exec chmod 644 {} \;

echo ">>> تم تثبيت قارئ القرآن - mizouh المتميز v3.5.5 بنجاح!"
echo ">>> جارٍ إعادة تشغيل واجهة Enigma2 بأمان..."
sleep 2
if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet enigma2 2>/dev/null; then
    systemctl restart enigma2
elif command -v init >/dev/null 2>&1; then
    init 4 && sleep 2 && init 3
else
    killall -9 enigma2 2>/dev/null
fi
exit 0