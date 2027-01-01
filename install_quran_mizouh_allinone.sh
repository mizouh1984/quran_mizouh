#!/bin/sh
# =========================================================================
# قارئ القرآن - mizouh المتميز (الإصدار v3.6.2) - ملف تثبيت شامل (All-in-One)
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

echo ">>> جارٍ تثبيت قارئ القرآن - mizouh المتميز (الإصدار v3.6.2)..."
rm -rf "$PLUGIN_DIR"
mkdir -p "$PLUGIN_DIR/locale"

cat << 'QURAN_MIZOUH_EOF' > "/usr/lib/enigma2/python/Plugins/Extensions/QuranMizouh/plugin.py"
# -*- coding: utf-8 -*-
"""
قارئ القرآن - mizouh المتميز (Quran Reader - mizouh Al-Mutamayiz)
Enigma2 FullHD (1920x1080) Plugin v3.6.2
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

MUSHAF_W = 592
MUSHAF_H = 836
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
        self._dismissed_update_ver = None
        self.pending_download_status = None
        self.is_downloading_offline = False
        self._closing_for_skin_reload = False

        self.reciters = self.api.get_reciters_by_riwaya(self.riwaya)
        self._reciter_list_snapshot = [dict(r) for r in self.reciters]
        self.current_reciter = dict(next((r for r in self.reciters if r["id"] == saved_reciter_id), self.reciters[0]))
        self._last_hafs_reciter_id = self.current_reciter["id"] if self.riwaya in ("hafs", "tajweed") else ""
        self._last_warsh_reciter_id = self.current_reciter["id"] if self.riwaya == "warsh" else ""

        self["header_title"] = Label(f"قارئ القرآن - mizouh المتميز   v{PLUGIN_VERSION}")
        self["riwaya_label"] = Label("")
        self["pane_btn_reciters"] = Label("▶ يمين: القراء")
        self["pane_btn_surahs"] = Label("◀ يسار: السور")
        self["pane_bar_reciters"] = Label("")
        self["pane_bar_surahs"] = Label("")
        self["reciter_active_bar"] = Label("")
        self["surah_active_bar"] = Label("")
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
        self["status_bar"] = Label(f"v{PLUGIN_VERSION} · زر 6/AUDIO: اختيار القارئ · 7/8: تبديل سريع")
        self["controls_hint"] = Label(
            "6 / AUDIO: قائمة القراء   ·   7/8: القارئ السابق/التالي   ·   ▶ يمين: القراء   ·   ◀ يسار: السور   ·   CH±: صفحة   ·   0: صورة/نص   ·   REC: تحميل   ·   MENU: القائمة"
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

        # Dedicated AUDIO button opens full Reciters ChoiceBox on every Enigma2 remote
        self["audio_key_actions"] = ActionMap(
            ["InfobarAudioSelectionActions"],
            {
                "audioSelection": self.open_reciter_picker,
            },
            -1,
        )

        # Quick numeric shortcuts (ActionMap avoids passing extra digit arg; handlers also accept *args):
        # 0 = Mushaf Image/Text | 1 = Split-Screen Tafsir | 2 = Recitation Quiz | 3 = Mutashabihat | 4 = Tajweed Guide
        # 5 = Surah Info Card | 6 = Reciters Picker | 7 = Prev Reciter | 8 = Next Reciter | 9 = Active Stream Info
        self["num_actions"] = ActionMap(
            ["NumberActions"],
            {
                "0": self.toggle_mushaf_mode_quick,
                "1": self.open_split_tafsir,
                "2": self.open_recitation_quiz,
                "3": self.show_mutashabihat_alert,
                "4": self.show_tajweed_guide,
                "5": self.show_highlighted_surah_card,
                "6": self.open_reciter_picker,
                "7": self.prev_reciter_quick,
                "8": self.next_reciter_quick,
                "9": self.show_active_stream_info,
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
        # High-quality smooth scaler (1) keeps WQHD Mushaf calligraphy & diacritics razor-sharp on TV!
        para = (MUSHAF_W, MUSHAF_H, 1, 1, False, 1, "#FAF6EC")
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
            self["reciter_active_bar"].show()
            self["surah_active_bar"].hide()
            self["pane_btn_reciters"].setText("● ▶ يمين: القراء")
            self["pane_btn_surahs"].setText("◀ يسار: السور")
            self["reciter_title"].setText(f"▶ القراء ({riwaya_title} · {len(self.reciters)}) [نشط]")
            self["surah_title"].setText("سور القرآن الكريم (114)")
            if announce:
                self["status_bar"].setText("▶ القائمة النشطة: القراء — ▲▼ للاختيار · OK للتشغيل")
        else:
            self["pane_bar_reciters"].hide()
            self["pane_bar_surahs"].show()
            self["reciter_active_bar"].hide()
            self["surah_active_bar"].show()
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
            self.populate_lists(keep_current=True, preserve_highlight=True)
        update_info = result.get("update")
        if not update_info:
            return

        new_ver = str(update_info.get("version", "")).strip()
        if not new_ver or self._dismissed_update_ver == new_ver:
            return
        self._prompt_update_confirmation(update_info)

    def _prompt_update_confirmation(self, update_info):
        """Always asks the user (YES / NO) before downloading & installing any update."""
        new_ver = str(update_info.get("version", "")).strip()
        changelog = str(update_info.get("changelog_ar") or update_info.get("changelog_en") or "").strip()
        if len(changelog) > 190:
            changelog = changelog[:187].rstrip() + "..."
        msg = (
            f"تحديث جديد متاح (v{PLUGIN_VERSION} → v{new_ver})\n"
            f"{changelog}\n\n"
            f"هل تريد التحديث الآن أم لا؟"
        )

        def _on_choice(confirmed):
            if confirmed:
                self.apply_ota_update(update_info)
            else:
                self._dismissed_update_ver = new_ver
                self["status_bar"].setText(f"تم تأجيل التحديث v{new_ver}")

        self.session.openWithCallback(
            _on_choice,
            MessageBox,
            msg,
            MessageBox.TYPE_YESNO,
        )

    def apply_ota_update(self, update_info):
        new_ver = str(update_info.get("version", "")).strip()
        self["status_bar"].setText(f"جارٍ تحميل والتحقق من التحديث v{new_ver}...")
        self.save_playback_position(flush_disk=True)
        ok, message = self.updater.download_and_install_update(update_info)
        if ok:
            self.session.openWithCallback(
                lambda _res=None: self.session.open(TryQuitMainloop, 3),
                MessageBox,
                f"{message}\nجارٍ إعادة تشغيل Enigma2 لتفعيل الإصدار v{new_ver}...",
                MessageBox.TYPE_INFO,
                timeout=4,
            )
        else:
            self["status_bar"].setText("تعذر التحديث — لم يتم إعادة التشغيل")
            self.session.open(MessageBox, message, MessageBox.TYPE_ERROR, timeout=8)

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

    def populate_lists(self, keep_current=False, preserve_highlight=False):
        highlighted_reciter_id = None
        if preserve_highlight:
            try:
                cur = self["reciter_list"].getCurrent()
                if cur and len(cur) > 1 and isinstance(cur[1], dict):
                    highlighted_reciter_id = cur[1].get("id")
            except Exception:
                highlighted_reciter_id = None

        self.reciters = self.api.get_reciters_by_riwaya(self.riwaya)
        if not self.reciters:
            return
        if not keep_current or self.current_reciter["id"] not in [r["id"] for r in self.reciters]:
            self.current_reciter = dict(self.reciters[0])
        else:
            matched_cur = next((r for r in self.reciters if r["id"] == self.current_reciter["id"]), None)
            if matched_cur:
                self.current_reciter = dict(matched_cur)

        riwaya_title = self._riwaya_display_title()
        self._reciter_list_snapshot = [dict(r) for r in self.reciters]
        self["reciter_list"].setList([(r["name_ar"], dict(r)) for r in self._reciter_list_snapshot])
        target_rec_id = highlighted_reciter_id if (preserve_highlight and highlighted_reciter_id and self.active_pane == "reciters") else self.current_reciter["id"]
        idx_rec = next((i for i, r in enumerate(self._reciter_list_snapshot) if r["id"] == target_rec_id), 0)
        try:
            self["reciter_list"].moveToIndex(idx_rec)
        except Exception:
            pass

        # Populate the 114-Surah MenuList ONCE (never rebuild 114 entries on Riwaya/Reciter switch!)
        if not self._surah_list_populated:
            self["surah_list"].setList([(f"{s['number']:03d} - سورة {s['name_ar']}", s) for s in SURAHS_LIST])
            self._surah_list_populated = True
        if not preserve_highlight:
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
        try:
            self.session.nav.playService(sref)
            self.play_state = "playing"
        except Exception as err:
            self.play_state = "stopped"
            self["status_bar"].setText(f"✖ تعذر تشغيل {reciter['name_ar']}: {err}")
            return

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
        if not self.show_mushaf:
            self.show_mushaf = True
            config.plugins.quranmizouh.show_mushaf.value = True
        _save_persistent_state(flush_enigma_config=True)
        self.update_display_mode(trigger_image=True)
        label = "صورة المصحف WQHD" if self.mushaf_mode == "image" else "المصحف النصي"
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
            self.current_reciter = dict(matched_pref or next_reciters[0])
            self.last_pos_sec = 0.0
            self.pending_resume_sec = None
            self.pending_resume_ayah = None
            self.current_ayah = 1

        if next_riwaya == "tajweed":
            self.show_mushaf = True
            self.mushaf_mode = "image"
            config.plugins.quranmizouh.show_mushaf.value = True
            config.plugins.quranmizouh.mushaf_mode.value = "image"

        self._predecoded_page_key = None
        self._predecoding_page_key = None
        self._predecoded_pixmap = None
        self.save_playback_position(flush_disk=True)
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

    def _resolve_selected_reciter(self):
        """Reliably resolves the highlighted reciter using snapshot + getCurrent() + getSelectedIndex()."""
        snapshot = getattr(self, "_reciter_list_snapshot", None) or self.reciters
        chosen = None
        try:
            sel = self["reciter_list"].getCurrent()
            if sel and len(sel) > 1 and isinstance(sel[1], dict) and sel[1].get("id"):
                chosen = dict(sel[1])
        except Exception:
            chosen = None
        if chosen is None:
            try:
                idx = self["reciter_list"].getSelectedIndex()
                if idx is not None and 0 <= idx < len(snapshot):
                    chosen = dict(snapshot[idx])
            except Exception:
                chosen = None
        if chosen is None:
            try:
                idx2 = self["reciter_list"].l.getCurrentSelectionIndex()
                if idx2 is not None and 0 <= idx2 < len(snapshot):
                    chosen = dict(snapshot[idx2])
            except Exception:
                chosen = None
        if chosen and chosen.get("id"):
            fresh = self.api.find_reciter_by_id(chosen["id"])
            if fresh:
                chosen = dict(fresh)
        return chosen

    def _apply_selected_reciter(self, chosen, auto_play=True):
        """Atomically switches active reciter, resets resume position, syncs list highlight, and starts playback."""
        if not chosen or not chosen.get("id"):
            return
        fresh = self.api.find_reciter_by_id(chosen["id"])
        rec = dict(fresh) if fresh else dict(chosen)
        self.current_reciter = rec
        if self.riwaya == "warsh":
            self._last_warsh_reciter_id = rec.get("id", "")
        else:
            self._last_hafs_reciter_id = rec.get("id", "")

        # Always start newly selected reciter cleanly from 00:00 (never seek using previous reciter's timestamp!)
        self.last_pos_sec = 0.0
        self.pending_resume_sec = None
        self.pending_resume_ayah = None
        self.current_ayah = 1
        self._max_pos_sec = 0.0
        self._last_known_total_sec = 0.0

        snapshot = getattr(self, "_reciter_list_snapshot", None) or self.reciters
        idx_rec = next((i for i, r in enumerate(snapshot) if r.get("id") == rec.get("id")), -1)
        if idx_rec >= 0:
            try:
                self["reciter_list"].moveToIndex(idx_rec)
            except Exception:
                pass

        self.save_playback_position(flush_disk=True)
        riwaya_title = self._riwaya_display_title()
        surah_name = SURAHS_LIST[self.current_surah - 1]["name_ar"]
        self["riwaya_label"].setText(f"{riwaya_title}  ·  {rec['name_ar']}")
        self["status_bar"].setText(f"▶ جارٍ تشغيل: {rec['name_ar']} · سورة {surah_name}")
        self._refresh_audio_only_label()
        if auto_play:
            self.play_continuous_surah(resume_sec=None)

    def open_reciter_picker(self, *args):
        """Key 6 / AUDIO / MENU: Opens full-screen ChoiceBox listing ALL reciters for instant UP/DOWN/OK selection."""
        recs = list(self.api.get_reciters_by_riwaya(self.riwaya) or self.reciters)
        if not recs:
            self["status_bar"].setText("لا توجد قائمة قراء متاحة حالياً")
            return
        cur_id = self.current_reciter.get("id", "")
        choices = [
            (f"{'✔ ' if r['id'] == cur_id else '   '}{i + 1:02d} - {r['name_ar']}", dict(r))
            for i, r in enumerate(recs)
        ]
        riwaya_title = self._riwaya_display_title()

        def _on_pick(selected):
            if selected and len(selected) >= 2 and isinstance(selected[1], dict):
                self._apply_selected_reciter(selected[1], auto_play=True)

        try:
            from Screens.ChoiceBox import ChoiceBox
            self.session.openWithCallback(
                _on_pick,
                ChoiceBox,
                title=f"اختر القارئ ({riwaya_title} · {len(recs)} قارئاً)",
                list=choices,
            )
        except Exception as err:
            self["status_bar"].setText(f"تعذر فتح قائمة القراء: {err}")

    def prev_reciter_quick(self, *args):
        """Key 7: Instantly switches to the previous reciter in current Riwaya."""
        recs = self.api.get_reciters_by_riwaya(self.riwaya) or self.reciters
        if not recs:
            return
        cur_id = self.current_reciter.get("id", "")
        idx = next((i for i, r in enumerate(recs) if r["id"] == cur_id), 0)
        self._apply_selected_reciter(recs[(idx - 1) % len(recs)], auto_play=True)

    def next_reciter_quick(self, *args):
        """Key 8: Instantly switches to the next reciter in current Riwaya."""
        recs = self.api.get_reciters_by_riwaya(self.riwaya) or self.reciters
        if not recs:
            return
        cur_id = self.current_reciter.get("id", "")
        idx = next((i for i, r in enumerate(recs) if r["id"] == cur_id), 0)
        self._apply_selected_reciter(recs[(idx + 1) % len(recs)], auto_play=True)

    def show_active_stream_info(self, *args):
        """Key 9: Displays active reciter ID, Riwaya, audio engine, and exact streaming URL for quick troubleshooting."""
        rec = self.current_reciter or {}
        surah_name = SURAHS_LIST[self.current_surah - 1]["name_ar"]
        url = self.api.build_audio_url(rec, self.current_surah)
        svc_type = self._get_player_service_type()
        engine = "Exteplayer3 (5002)" if svc_type == 5002 else "GStreamer (4097)"
        msg = (
            f"معلومات البث الحالي (v{PLUGIN_VERSION})\n\n"
            f"القارئ: {rec.get('name_ar', '')}\n"
            f"المعرّف: {rec.get('id', '')}  ·  الرواية: {self.riwaya}\n"
            f"السورة: {self.current_surah:03d} - {surah_name}\n"
            f"المحرك: {engine}  ·  الحالة: {self.play_state}\n\n"
            f"الرابط:\n{url}"
        )
        self.session.open(MessageBox, msg, MessageBox.TYPE_INFO, timeout=10)

    def _resolve_selected_surah_num(self):
        try:
            idx = self["surah_list"].getSelectedIndex()
            if idx is not None and 0 <= idx < len(SURAHS_LIST):
                return int(SURAHS_LIST[idx]["number"])
        except Exception:
            pass
        try:
            sel = self["surah_list"].getCurrent()
            if sel and len(sel) > 1 and isinstance(sel[1], dict):
                return int(sel[1]["number"])
        except Exception:
            pass
        return None

    def move_up(self):
        """Zero-lag list navigation; seamlessly crosses from Surah #1 UP into Reciters list."""
        if self.active_pane == "reciters":
            self["reciter_list"].up()
        else:
            try:
                if self["surah_list"].getSelectedIndex() == 0 and self.reciters:
                    self.active_pane = "reciters"
                    self["reciter_list"].moveToIndex(len(self.reciters) - 1)
                    self._update_pane_focus_ui(announce=True)
                    return
            except Exception:
                pass
            self["surah_list"].up()

    def move_down(self):
        """Zero-lag list navigation; seamlessly crosses from last Reciter DOWN into Surahs list."""
        if self.active_pane == "reciters":
            try:
                if self["reciter_list"].getSelectedIndex() >= len(self.reciters) - 1:
                    self.active_pane = "surahs"
                    self["surah_list"].moveToIndex(0)
                    self._update_pane_focus_ui(announce=True)
                    return
            except Exception:
                pass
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
            chosen = self._resolve_selected_reciter()
            if not chosen:
                self.open_reciter_picker()
                return
            if chosen["id"] == self.current_reciter.get("id") and self.play_state in ("playing", "paused"):
                self.toggle_play_pause()
                return
            self._apply_selected_reciter(chosen, auto_play=True)
        else:
            chosen_num = self._resolve_selected_surah_num()
            if chosen_num is None:
                return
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
        if action == "pick_reciter":
            self.open_reciter_picker()
            return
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
                if not same_audio_group:
                    self.last_pos_sec = 0.0
                    self.pending_resume_sec = None
                    self.pending_resume_ayah = None
                    self.current_ayah = 1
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
        self.populate_lists(keep_current=True, preserve_highlight=True)
        update_info = self.updater.check_for_update()
        if update_info:
            self._dismissed_update_ver = None
            self._prompt_update_confirmation(update_info)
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
        self._pick_reciter_entry = getConfigListEntry(
            "🎙 اختيار القارئ من القائمة الكاملة (حفص / ورش) [زر 6 / AUDIO]",
            ConfigNothing(),
        )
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
            self._pick_reciter_entry,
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
        if cur is self._pick_reciter_entry:
            self.close("pick_reciter")
            return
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
        <widget name="reciter_active_bar" position="1372,202" size="464,4" backgroundColor="{p['accent']}" zPosition="3" />
        <widget name="reciter_list" position="1372,208" size="464,230" itemHeight="38" font="Regular;22" foregroundColor="{p['text']}" backgroundColor="{p['sidebar']}" foregroundColorSelected="#090E0D" backgroundColorSelected="{p['accent']}" enableWrapAround="1" scrollbarMode="showOnDemand" zPosition="2" />
        <eLabel position="1372,446" size="464,2" backgroundColor="{p['divider']}" />
        <widget name="surah_title" position="1372,456" size="464,34" font="Regular;23" foregroundColor="{p['accent']}" backgroundColor="{p['sidebar']}" halign="right" transparent="1" />
        <widget name="surah_active_bar" position="1372,490" size="464,4" backgroundColor="{p['accent']}" zPosition="3" />
        <widget name="surah_list" position="1372,496" size="464,434" itemHeight="38" font="Regular;22" foregroundColor="{p['text']}" backgroundColor="{p['sidebar']}" foregroundColorSelected="#090E0D" backgroundColorSelected="{p['accent']}" enableWrapAround="1" scrollbarMode="showOnDemand" zPosition="2" />

        <!-- Center Pure Real Printed WQHD Mushaf Page (592x836, smooth high-quality scaling, ZERO overlay boxes) -->
        <widget name="mushaf_frame_bg" position="700,96" size="616,852" backgroundColor="{p['mushaf_frame']}" zPosition="-1" transparent="0" />
        <widget name="mushaf_page" position="712,104" size="592,836" alphatest="blend" zPosition="1" />

        <!-- Interactive Text Mushaf Fallback -->
        <widget name="mushaf_text" position="708,110" size="600,824" font="Regular;30" foregroundColor="{p['text']}" backgroundColor="{p['panel']}" halign="right" zPosition="4" />

        <!-- Audio-Only Sanctuary View (Unified panel + mathematically exact center!) -->
        <widget name="audio_only_bg" position="64,96" size="1252,852" backgroundColor="{p['panel']}" zPosition="3" transparent="0" />
        <widget name="audio_only_status" position="96,128" size="1188,788" font="Regular;40" foregroundColor="{p['title']}" backgroundColor="{p['panel']}" halign="center" valign="center" transparent="1" zPosition="5" />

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
import re
import shutil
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
PLUGIN_REL_PREFIX = "usr/lib/enigma2/python/Plugins/Extensions/QuranMizouh/"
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


def _extract_plugin_version_from_text(text):
    m = re.search(r'PLUGIN_VERSION\s*=\s*["\']([^"\']+)["\']', str(text or ""))
    return m.group(1).strip() if m else ""


def _clear_pycache(target_dir):
    for root, dirs, _files in os.walk(target_dir):
        if "__pycache__" in dirs:
            cache_path = os.path.join(root, "__pycache__")
            try:
                shutil.rmtree(cache_path, ignore_errors=True)
            except OSError:
                pass
            dirs.remove("__pycache__")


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
            headers={
                "User-Agent": f"QuranMizouh-Updater/{PLUGIN_VERSION}",
                "Cache-Control": "no-cache, no-store, must-revalidate",
                "Pragma": "no-cache",
            },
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
        verifies PLUGIN_VERSION inside the archive BEFORE extracting (prevents infinite restart loops!),
        extracts cleanly into QuranMizouh, clears stale __pycache__, and verifies version on disk.
        """
        enough_space, free_bytes = _has_enough_flash_space("/")
        if not enough_space:
            free_mb = round(free_bytes / (1024.0 * 1024.0), 2)
            return False, f"المساحة الحرة على الفلاش ({free_mb} MB) أقل من 5 MB — تم إلغاء التحديث حمايةً للرسيفر."

        expected_ver = str(manifest.get("version", "")).strip()
        pkg_url = manifest.get("package_url") or PACKAGE_TAR_URL
        tmp_part = "/tmp/quran_mizouh_ota.tar.gz.part"
        tmp_tar = "/tmp/quran_mizouh_ota.tar.gz"
        try:
            data = self._fetch_bytes(pkg_url, timeout=30)
            if not data or len(data) < 2048:
                return False, "ملف التحديث المستلم من GitHub غير مكتمل."

            with open(tmp_part, "wb") as f:
                f.write(data)
            os.replace(tmp_part, tmp_tar)

            with tarfile.open(tmp_tar, "r:gz") as tar:
                members = []
                archive_ver = ""
                for m in tar.getmembers():
                    norm_name = m.name.lstrip("./")
                    if not norm_name.startswith(PLUGIN_REL_PREFIX) or ".." in norm_name:
                        continue
                    if norm_name == PLUGIN_REL_PREFIX + "version.py":
                        vf = tar.extractfile(m)
                        if vf:
                            archive_ver = _extract_plugin_version_from_text(vf.read().decode("utf-8", errors="ignore"))
                    members.append(m)

                if not members:
                    return False, "حزمة التحديث على GitHub لا تحتوي على ملفات البلوجن المطلوبة — لم يتم إعادة التشغيل."

                if not archive_ver:
                    return False, "تعذر قراءة رقم الإصدار داخل حزمة التحديث — لم يتم إعادة التشغيل."

                if _parse_version(archive_ver) <= _parse_version(PLUGIN_VERSION):
                    return False, (
                        f"ملف الحزمة على GitHub لا يزال بالإصدار القديم (v{archive_ver}) وليس الإصدار الجديد (v{expected_ver}).\n"
                        f"يرجى رفع ملف enigma2-plugin-extensions-quranmizouh.tar.gz المحدّث إلى المستودع أولاً.\n"
                        f"تم إلغاء التحديث بدون إعادة تشغيل."
                    )

                for m in members:
                    norm_name = m.name.lstrip("./")
                    rel_path = norm_name[len(PLUGIN_REL_PREFIX):]
                    if not rel_path:
                        continue
                    dest_path = os.path.join(PLUGIN_DIR, rel_path)
                    if m.isdir():
                        os.makedirs(dest_path, exist_ok=True)
                    elif m.isfile():
                        os.makedirs(os.path.dirname(dest_path), exist_ok=True)
                        src = tar.extractfile(m)
                        if src is None:
                            continue
                        part_dest = dest_path + ".part"
                        with src, open(part_dest, "wb") as out:
                            shutil.copyfileobj(src, out)
                        os.replace(part_dest, dest_path)

            _clear_pycache(PLUGIN_DIR)
            _apply_safe_permissions(PLUGIN_DIR)

            # Post-extract disk verification: never claim success if version.py wasn't updated!
            disk_ver = ""
            ver_path = os.path.join(PLUGIN_DIR, "version.py")
            if os.path.exists(ver_path):
                with open(ver_path, "r", encoding="utf-8", errors="ignore") as vf:
                    disk_ver = _extract_plugin_version_from_text(vf.read())
            if _parse_version(disk_ver) <= _parse_version(PLUGIN_VERSION):
                return False, f"تعذر تحديث ملف الإصدار على القرص (الحالي: v{disk_ver}) — لم يتم إعادة التشغيل."

            return True, f"تم تثبيت التحديث الجديد (v{disk_ver}) بنجاح من GitHub!"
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

PLUGIN_VERSION = "3.6.2"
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
    {"id": "afasy-hafs", "name_ar": "مشاري راشد العفاسي", "name_en": "Mishary Rashid Alafasy", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/mishary-alafasy/r1/", "quran_com_id": 7},
    {"id": "ali-jaber-hafs", "name_ar": "علي عبد الله جابر", "name_en": "Ali Abdullah Jaber", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/ali-jaber/r1/", "quran_com_id": 0},
    {"id": "ajmy-hafs", "name_ar": "أحمد بن علي العجمي", "name_en": "Ahmad bin Ali Al-Ajmy", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/ahmad-ajmi/r1/", "quran_com_id": 0},
    {"id": "abdulbasit-hafs", "name_ar": "عبد الباسط عبد الصمد (مرتل)", "name_en": "Abdul Basit (Murattal)", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/abdulbasit-abdulsamad/r3/", "quran_com_id": 2},
    {"id": "abdulbasit-mujawwad", "name_ar": "عبد الباسط عبد الصمد (مجود)", "name_en": "Abdul Basit (Mujawwad)", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/abdulbasit-abdulsamad/r1/", "quran_com_id": 1},
    {"id": "husary-hafs", "name_ar": "محمود خليل الحصري (مرتل)", "name_en": "Al-Husary (Murattal)", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/mahmoud-husary/r1/", "quran_com_id": 6},
    {"id": "husary-muallim", "name_ar": "محمود خليل الحصري (المعلم)", "name_en": "Al-Husary (Muallim)", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/mahmoud-husary/r6/", "quran_com_id": 12},
    {"id": "minshawi-hafs", "name_ar": "محمد صديق المنشاوي (مرتل)", "name_en": "Al-Minshawi (Murattal)", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/muhammad-minshawi/r1/", "quran_com_id": 9},
    {"id": "minshawi-mujawwad", "name_ar": "محمد صديق المنشاوي (مجود)", "name_en": "Al-Minshawi (Mujawwad)", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/muhammad-minshawi/r2/", "quran_com_id": 8},
    {"id": "sudais-hafs", "name_ar": "عبد الرحمن السديس", "name_en": "Abdul Rahman Al-Sudais", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/abdulrahman-sudais/r1/", "quran_com_id": 3},
    {"id": "shuraim-hafs", "name_ar": "سعود الشريم", "name_en": "Saud Al-Shuraim", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/saud-shuraim/r1/", "quran_com_id": 10},
    {"id": "shatri-hafs", "name_ar": "أبو بكر الشاطري", "name_en": "Abu Bakr Al-Shatri", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/abubakr-shatri/r1/", "quran_com_id": 4},
    {"id": "rifai-hafs", "name_ar": "هاني الرفاعي", "name_en": "Hani Ar-Rifai", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/hani-rifai/r1/", "quran_com_id": 5},
    {"id": "maher-hafs", "name_ar": "ماهر المعيقلي", "name_en": "Maher Al-Muaiqly", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/maher-muaiqly/r1/", "quran_com_id": 0},
    {"id": "ghamdi-hafs", "name_ar": "سعد الغامدي", "name_en": "Saad Al-Ghamdi", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/saad-ghamdi/r1/", "quran_com_id": 0},
    {"id": "dosari-hafs", "name_ar": "ياسر الدوسري", "name_en": "Yasser Al-Dosari", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/yasser-dosari/r1/", "quran_com_id": 0},
    {"id": "qatami-hafs", "name_ar": "ناصر القطامي", "name_en": "Nasser Al-Qatami", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/nasser-qatami/r1/", "quran_com_id": 0},
    {"id": "fares-hafs", "name_ar": "فارس عباد", "name_en": "Fares Abbad", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/fares-abbad/r1/", "quran_com_id": 0},
    {"id": "idris-hafs", "name_ar": "إدريس أبكر", "name_en": "Idris Abkar", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/idrees-abkar/r1/", "quran_com_id": 0},
    {"id": "ayyub-hafs", "name_ar": "محمد أيوب", "name_en": "Muhammad Ayyub", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/muhammad-ayyub/r1/", "quran_com_id": 0},
    {"id": "hudhaify-hafs", "name_ar": "علي الحذيفي", "name_en": "Ali Al-Hudhaify", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/ali-hudhaifi/r1/", "quran_com_id": 0},
    {"id": "jaleel-hafs", "name_ar": "خالد الجليل", "name_en": "Khalid Al-Jaleel", "riwaya": "hafs", "server": "https://cdn.mp3quran.net/audio/khalid-jalil/r1/", "quran_com_id": 0},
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
    {"id": "qazabri-warsh", "name_ar": "عمر القزابري", "name_en": "Omar Al-Qazabri", "riwaya": "warsh", "server": "https://cdn.mp3quran.net/audio/omar-kazabri/r1/", "quran_com_id": 0},
    {"id": "yassin-warsh", "name_ar": "ياسين الجزائري", "name_en": "Yassin Al-Jazaery", "riwaya": "warsh", "server": "https://cdn.mp3quran.net/audio/yassen-jazairi/r1/", "quran_com_id": 0},
    {"id": "kouchi-warsh", "name_ar": "العيون الكوشي", "name_en": "Laayoun El-Kouchi", "riwaya": "warsh", "server": "https://cdn.mp3quran.net/audio/laayoun-kouchi/r1/", "quran_com_id": 0},
    {"id": "abdulbasit-warsh", "name_ar": "عبد الباسط عبد الصمد (ورش)", "name_en": "Abdul Basit (Warsh)", "riwaya": "warsh", "server": "https://cdn.mp3quran.net/audio/abdulbasit-abdulsamad/r2/", "quran_com_id": 0},
    {"id": "husary-warsh", "name_ar": "محمود خليل الحصري (ورش)", "name_en": "Al-Husary (Warsh)", "riwaya": "warsh", "server": "https://cdn.mp3quran.net/audio/mahmoud-husary/r3/", "quran_com_id": 0},
    {"id": "belalya-warsh", "name_ar": "رشيد بلعالية", "name_en": "Rachid Belalya", "riwaya": "warsh", "server": "https://cdn.mp3quran.net/audio/rachid-belalia/r1/", "quran_com_id": 0},
    {"id": "ibrahim-dosari-warsh", "name_ar": "إبراهيم الدوسري (ورش)", "name_en": "Ibrahim Al-Dosari (Warsh)", "riwaya": "warsh", "server": "https://cdn.mp3quran.net/audio/ibrahim-dosari/r1/", "quran_com_id": 0},
    {"id": "edghouch-warsh", "name_ar": "عبد الكريم الدغوش (ورش)", "name_en": "Abdulkareem Edghouch (Warsh)", "riwaya": "warsh", "server": "https://cdn.mp3quran.net/audio/abdulkareem-edghouch/r1/", "quran_com_id": 0},
    {"id": "deeban-warsh", "name_ar": "أحمد ديبان (ورش)", "name_en": "Ahmad Deeban (Warsh)", "riwaya": "warsh", "server": "https://cdn.mp3quran.net/audio/ahmad-deeban/r7/", "quran_com_id": 0},
    {"id": "abdulkareem-warsh", "name_ar": "محمد عبد الكريم (ورش)", "name_en": "Muhammad Abdulkareem (Warsh)", "riwaya": "warsh", "server": "https://cdn.mp3quran.net/audio/muhammad-abdulkareem/r2/", "quran_com_id": 0},
    {"id": "souilass-warsh", "name_ar": "يونس اسويلص (ورش)", "name_en": "Younes Souilass (Warsh)", "riwaya": "warsh", "server": "https://cdn.mp3quran.net/audio/younes-souilass/r1/", "quran_com_id": 0},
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
        dead_markers = ("/hsn/", "/m_daif/", "/h_kabbir/", "server11.mp3quran.net/hazza/")
        loaded = []
        if os.path.exists(CATALOG_FILE):
            try:
                with open(CATALOG_FILE, "r", encoding="utf-8") as f:
                    data = json.load(f)
                    raw_list = data.get("reciters", [])
                    if isinstance(raw_list, list):
                        loaded = raw_list
            except Exception:
                loaded = []

        # Always prioritize verified built-in direct CDN URLs and reject dead/legacy 404 entries!
        merged = []
        seen_ids = set()
        for item in BUILTIN_RECITERS:
            merged.append(dict(item))
            seen_ids.add(item["id"])
        for item in loaded:
            if not isinstance(item, dict):
                continue
            rid = str(item.get("id") or "").strip()
            srv = str(item.get("server") or "").strip()
            riw = str(item.get("riwaya") or "").strip().lower()
            if not rid or rid in seen_ids or riw not in ("hafs", "warsh"):
                continue
            if not srv.startswith(("https://", "http://")):
                continue
            if any(m in srv for m in dead_markers):
                continue
            merged.append(dict(item))
            seen_ids.add(rid)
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
            return os.path.join(self.base_dir, "mushaf_pages_warsh_wqhd")
        return os.path.join(self.base_dir, "mushaf_pages_wqhd")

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
        target_jpg = os.path.join(ed_dir, f"page_{int(page_number):03d}.jpg")
        if os.path.exists(target_jpg) and os.path.getsize(target_jpg) > 2048:
            self._known_cached_pages.add(key)
            return target_jpg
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

        if ed == "tajweed":
            mirrors = [
                (f"https://cdn.jsdelivr.net/gh/QuranHub/quran-pages-images@main/ayat/tajweed/{p_num}.png", ".png"),
                (f"https://quran.ksu.edu.sa/tajweed_png/{p_num}.png", ".png"),
                (f"https://raw.githubusercontent.com/QuranHub/quran-pages-images/main/ayat/tajweed/{p_num}.png", ".png"),
            ]
        elif ed == "warsh":
            mirrors = [
                (f"https://android.quran.com/data/warsh/width_1260/page{p_num:03d}.png", ".png"),
                (f"https://cdn.jsdelivr.net/gh/QuranHub/quran-pages-images@main/kfgqpc/warsh/{p_num}.jpg", ".jpg"),
                (f"https://android.quran.com/data/warsh/width_1024/page{p_num:03d}.png", ".png"),
                (f"https://cdn.jsdelivr.net/gh/QuranHub/quran-pages-images@main/ayat/warsh/{p_num}.png", ".png"),
            ]
        else:
            mirrors = [
                (f"https://android.quran.com/data/width_1920/page{p_num:03d}.png", ".png"),
                (f"https://android.quran.com/data/width_1280/page{p_num:03d}.png", ".png"),
                (f"https://cdn.jsdelivr.net/gh/QuranHub/quran-pages-images@main/kfgqpc/hafs-wasat/{p_num}.jpg", ".jpg"),
                (f"https://cdn.jsdelivr.net/gh/QuranHub/quran-pages-images@main/ayat/hafs/{p_num}.png", ".png"),
            ]
        try:
            for url, ext in mirrors:
                target = os.path.join(ed_dir, f"page_{p_num:03d}{ext}")
                tmp = f"{target}.part"
                try:
                    req = urllib.request.Request(url, headers={"User-Agent": f"QuranMizouh-Enigma2/{PLUGIN_VERSION}"})
                    with urllib.request.urlopen(req, timeout=8, context=self._ssl_ctx) as resp, open(tmp, "wb") as out:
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
  "version": "3.6.2",
  "updated_at": "2027-01-01",
  "reciters_count": 47,
  "reciters": [
    {
      "id": "afasy-hafs",
      "name_ar": "مشاري راشد العفاسي",
      "name_en": "Mishary Rashid Alafasy",
      "name_fr": "Mishary Rashid Alafasy",
      "riwaya": "hafs",
      "country": "الكويت",
      "server": "https://cdn.mp3quran.net/audio/mishary-alafasy/r1/",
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
      "server": "https://cdn.mp3quran.net/audio/ali-jaber/r1/",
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
      "server": "https://cdn.mp3quran.net/audio/ahmad-ajmi/r1/",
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
      "server": "https://cdn.mp3quran.net/audio/abdulbasit-abdulsamad/r3/",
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
      "server": "https://cdn.mp3quran.net/audio/abdulbasit-abdulsamad/r1/",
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
      "server": "https://cdn.mp3quran.net/audio/mahmoud-husary/r1/",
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
      "server": "https://cdn.mp3quran.net/audio/mahmoud-husary/r6/",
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
      "server": "https://cdn.mp3quran.net/audio/muhammad-minshawi/r1/",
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
      "server": "https://cdn.mp3quran.net/audio/muhammad-minshawi/r2/",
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
      "server": "https://cdn.mp3quran.net/audio/abdulrahman-sudais/r1/",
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
      "server": "https://cdn.mp3quran.net/audio/saud-shuraim/r1/",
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
      "server": "https://cdn.mp3quran.net/audio/abubakr-shatri/r1/",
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
      "server": "https://cdn.mp3quran.net/audio/hani-rifai/r1/",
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
      "server": "https://cdn.mp3quran.net/audio/maher-muaiqly/r1/",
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
      "server": "https://cdn.mp3quran.net/audio/saad-ghamdi/r1/",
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
      "server": "https://cdn.mp3quran.net/audio/yasser-dosari/r1/",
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
      "server": "https://cdn.mp3quran.net/audio/nasser-qatami/r1/",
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
      "server": "https://cdn.mp3quran.net/audio/fares-abbad/r1/",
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
      "server": "https://cdn.mp3quran.net/audio/idrees-abkar/r1/",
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
      "server": "https://cdn.mp3quran.net/audio/muhammad-ayyub/r1/",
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
      "server": "https://cdn.mp3quran.net/audio/ali-hudhaifi/r1/",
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
      "server": "https://cdn.mp3quran.net/audio/khalid-jalil/r1/",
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
      "server": "https://cdn.mp3quran.net/audio/omar-kazabri/r1/",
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
      "server": "https://cdn.mp3quran.net/audio/yassen-jazairi/r1/",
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
      "server": "https://cdn.mp3quran.net/audio/laayoun-kouchi/r1/",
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
      "server": "https://cdn.mp3quran.net/audio/abdulbasit-abdulsamad/r2/",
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
      "server": "https://cdn.mp3quran.net/audio/mahmoud-husary/r3/",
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
      "server": "https://cdn.mp3quran.net/audio/rachid-belalia/r1/",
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
      "server": "https://cdn.mp3quran.net/audio/ibrahim-dosari/r1/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "edghouch-warsh",
      "name_ar": "عبد الكريم الدغوش (ورش)",
      "name_en": "Abdulkareem Edghouch (Warsh)",
      "name_fr": "Abdulkareem Edghouch (Warsh)",
      "riwaya": "warsh",
      "country": "المغرب",
      "server": "https://cdn.mp3quran.net/audio/abdulkareem-edghouch/r1/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "deeban-warsh",
      "name_ar": "أحمد ديبان (ورش)",
      "name_en": "Ahmad Deeban (Warsh)",
      "name_fr": "Ahmad Deeban (Warsh)",
      "riwaya": "warsh",
      "country": "المغرب",
      "server": "https://cdn.mp3quran.net/audio/ahmad-deeban/r7/",
      "quran_com_id": 0,
      "bitrate": "128 kbps"
    },
    {
      "id": "abdulkareem-warsh",
      "name_ar": "محمد عبد الكريم (ورش)",
      "name_en": "Muhammad Abdulkareem (Warsh)",
      "name_fr": "Muhammad Abdulkareem (Warsh)",
      "riwaya": "warsh",
      "country": "السودان",
      "server": "https://cdn.mp3quran.net/audio/muhammad-abdulkareem/r2/",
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
      "server": "https://cdn.mp3quran.net/audio/younes-souilass/r1/",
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
MDM0hTdMCgAAAABJRU5ErkJggg==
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

echo ">>> تم تثبيت قارئ القرآن - mizouh المتميز v3.6.2 بنجاح!"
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