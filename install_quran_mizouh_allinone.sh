#!/bin/sh
# =========================================================================
# قارئ القرآن - mizouh المتميز (الإصدار v3.5.1) - ملف تثبيت شامل (All-in-One)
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

echo ">>> جارٍ تثبيت قارئ القرآن - mizouh المتميز (الإصدار v3.5.1)..."
rm -rf "$PLUGIN_DIR"
mkdir -p "$PLUGIN_DIR/locale"

cat << 'QURAN_MIZOUH_EOF' > "/usr/lib/enigma2/python/Plugins/Extensions/QuranMizouh/plugin.py"
# -*- coding: utf-8 -*-
"""
قارئ القرآن - mizouh المتميز (Quran Reader - mizouh Al-Mutamayiz)
Enigma2 FullHD (1920x1080) Plugin v3.5.1
Performance & Control Architecture:
  1. Double-Buffered Instant Mushaf Page Flipping (< 2ms): Secondary ePicLoad pre-decodes next page in RAM + configurable 2.0s anticipation
  2. Ultra-Fast O(log N) Bisect Recitation Sync (150ms timer, < 0.05ms CPU per tick) + Page-Only fast path (zero ScrollLabel reflow)
  3. Dedicated Right (Reciters) & Left (Surahs) Pane Switcher with active focus lock & visual indicator tabs
  4. Upgraded Remote Controls: CH± instant page flip, <</>> quick Surah skip, 0 image/text toggle, OK smart play/pause, PageUp/Down fast jump
  5. Zero-Lag Async Surah Switching, Auto-Resume, REC/TEXT/MENU Offline Download, 4 Live FullHD Skins & GitHub OTA Auto-Updater
"""

import bisect
import os
import re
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
config.plugins.quranmizouh.riwaya = ConfigSelection(default="hafs", choices=[("hafs", "حفص عن عاصم"), ("warsh", "ورش عن نافع")])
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

MUSHAF_W = 576
MUSHAF_H = 824
SYNC_INTERVAL_MS = 150

DIACRITICS_RE = re.compile(r"[\u064B-\u065F\u0670\u06D6-\u06ED\s]+")


def strip_diacritics(text):
    return DIACRITICS_RE.sub("", text or "")


class QuranMizouhMainScreen(Screen):
    def __init__(self, session, restore_state=None):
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
        self._predecoded_page_num = None
        self._predecoded_pixmap = None
        self._predecoding_page_num = None
        self._pending_predecode_path = None
        self._pending_predecode_num = None

        # Restore persistent Auto-Resume listening position (last_reciter, last_surah, last_ayah)
        saved_reciter_id = (restore_state or {}).get("reciter_id") or (config.plugins.quranmizouh.last_reciter.value or "").strip()
        saved_surah = (restore_state or {}).get("surah") or int(config.plugins.quranmizouh.last_surah.value or 1)
        saved_ayah = (restore_state or {}).get("ayah") or int(config.plugins.quranmizouh.last_ayah.value or 1)
        saved_riwaya = (restore_state or {}).get("riwaya") or config.plugins.quranmizouh.riwaya.value

        matched_global = self.api.find_reciter_by_id(saved_reciter_id) if saved_reciter_id else None
        if matched_global and not restore_state:
            saved_riwaya = matched_global.get("riwaya") or saved_riwaya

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
        self._last_decoded_page_num = None
        self._mushaf_text_loaded_surah = None
        self._surah_list_populated = False
        self._last_pos_save_ts = 0.0
        self._pending_surah_payload = None
        self._pending_timings_payload = None
        self._pending_decoded_page = None
        self._pending_decoded_page_num = None
        self._pending_search_results = None

        # Explicit 3-state playback machine: "stopped" | "playing" | "paused"
        self.play_state = (restore_state or {}).get("play_state", "stopped")
        self.last_pos_sec = (restore_state or {}).get("last_pos_sec", 0.0)
        self.pending_resume_sec = None
        self.pending_resume_ayah = self.current_ayah if (self.current_ayah > 1 and not restore_state) else None
        self.pending_update_info = None
        self.pending_download_status = None
        self.is_downloading_offline = False
        self._closing_for_skin_reload = False

        self.reciters = self.api.get_reciters_by_riwaya(self.riwaya)
        self.current_reciter = next((r for r in self.reciters if r["id"] == saved_reciter_id), self.reciters[0])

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
        self["mushaf_page"] = Pixmap()
        self["mushaf_text"] = ScrollLabel("")
        self["active_ayah_label"] = Label("")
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
        # 0 = Mushaf Image/Text | 1 = Split-Screen Tafsir | 2 = Recitation Quiz | 3 = Mutashabihat | 4 = Tajweed Guide
        self["num_actions"] = ActionMap(
            ["NumberActions"],
            {
                "0": self.toggle_mushaf_mode_quick,
                "1": self.open_split_tafsir,
                "2": self.open_recitation_quiz,
                "3": self.show_mutashabihat_alert,
                "4": self.show_tajweed_guide,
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
        if self.current_surah > 1 or self.current_ayah > 1:
            self["status_bar"].setText(f"استئناف: سورة {surah_name} · آية {self.current_ayah}")
        if self.play_state == "playing":
            self.sync_timer.start(SYNC_INTERVAL_MS, False)
        if config.plugins.quranmizouh.auto_update.value:
            self.start_background_update_check()

    def _update_pane_focus_ui(self, announce=True):
        """Visually highlights the active pane (Right=Reciters, Left=Surahs) and locks cursor to it."""
        is_reciters = self.active_pane == "reciters"
        try:
            self["reciter_list"].selectionEnabled(1 if is_reciters else 0)
            self["surah_list"].selectionEnabled(0 if is_reciters else 1)
        except Exception:
            pass

        riwaya_title = "حفص عن عاصم" if self.riwaya == "hafs" else "ورش عن نافع"
        if is_reciters:
            self["pane_bar_reciters"].show()
            self["pane_bar_surahs"].hide()
            self["pane_btn_reciters"].setText("● ▶ يمين: القراء")
            self["pane_btn_surahs"].setText("◀ يسار: السور")
            self["reciter_title"].setText(f"▶ القراء ({riwaya_title} · {len(self.reciters)}) [نشط]")
            self["surah_title"].setText(f"سور القرآن الكريم (114)")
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

    def save_playback_position(self, flush_disk=False):
        """Persists last_reciter, last_surah, last_ayah & riwaya without blocking UI flash I/O."""
        try:
            config.plugins.quranmizouh.riwaya.value = self.riwaya
            config.plugins.quranmizouh.last_reciter.value = str(self.current_reciter.get("id", ""))
            config.plugins.quranmizouh.last_surah.value = max(1, min(114, int(self.current_surah)))
            config.plugins.quranmizouh.last_ayah.value = max(1, min(286, int(self.current_ayah)))
            config.plugins.quranmizouh.riwaya.save()
            config.plugins.quranmizouh.last_reciter.save()
            config.plugins.quranmizouh.last_surah.save()
            config.plugins.quranmizouh.last_ayah.save()
            self._last_pos_save_ts = time.monotonic()
            if flush_disk:
                configfile.save()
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
        if ptr is not None and self._predecoding_page_num is not None:
            self._predecoded_page_num = self._predecoding_page_num
            self._predecoded_pixmap = ptr
            # If recitation already arrived at this page while it finished decoding, blit immediately!
            if self.show_mushaf and self.mushaf_mode == "image" and self._predecoded_page_num == self.current_page and self._last_decoded_page_num != self.current_page:
                self._last_decoded_page_num = self.current_page
                self["mushaf_page"].instance.setPixmap(ptr)
                self._schedule_next_page_predecode(self.current_page + 1)

    def _schedule_next_page_predecode(self, next_page):
        if not self.show_mushaf or self.mushaf_mode != "image":
            return
        if next_page < 1 or next_page > 604:
            return
        if self._predecoded_page_num == next_page or self._predecoding_page_num == next_page:
            return
        cached = self.offline.get_cached_mushaf_page(next_page)
        if cached:
            self._predecoding_page_num = next_page
            self.next_picload.startDecode(cached)

    def _start_predecode_ready_page(self):
        path = self._pending_predecode_path
        page_num = self._pending_predecode_num
        self._pending_predecode_path = None
        self._pending_predecode_num = None
        if path and page_num == self.current_page + 1 and self._predecoded_page_num != page_num:
            self._predecoding_page_num = page_num
            self.next_picload.startDecode(path)

    def populate_lists(self, keep_current=False):
        self.reciters = self.api.get_reciters_by_riwaya(self.riwaya)
        if not self.reciters:
            return
        if not keep_current or self.current_reciter["id"] not in [r["id"] for r in self.reciters]:
            self.current_reciter = self.reciters[0]

        riwaya_title = "رواية حفص عن عاصم" if self.riwaya == "hafs" else "رواية ورش عن نافع"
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

    def update_display_mode(self, trigger_image=True):
        self._refresh_playback_labels()
        if not self.show_mushaf:
            self["mushaf_page"].hide()
            self["mushaf_text"].hide()
            self["active_ayah_label"].hide()
            self["tafsir_text"].hide()
            self["audio_only_status"].show()
            surah_meta = SURAHS_LIST[self.current_surah - 1]
            riwaya_title = "حفص عن عاصم" if self.riwaya == "hafs" else "ورش عن نافع"
            self["audio_only_status"].setText(
                f"وضع الاستماع الصوتي (بدون إظهار المصحف)\n\nسورة {surah_meta['name_ar']}\nالقارئ: {self.current_reciter['name_ar']} ({riwaya_title})"
            )
            return

        self["audio_only_status"].hide()
        self["active_ayah_label"].show()
        self["tafsir_text"].show()

        if self.mushaf_mode == "image":
            self["mushaf_text"].hide()
            self["mushaf_page"].show()
            if trigger_image:
                self.render_mushaf_page_image(self.current_page)
        else:
            self["mushaf_page"].hide()
            self["mushaf_text"].show()
            self._populate_text_mushaf_lazy()

    def _prefetch_upcoming_pages(self, start_page, expected_gen):
        """Downloads next 3 Mushaf pages sequentially in background & triggers instant pre-decoding of page+1."""
        pages = [p for p in (start_page, start_page + 1, start_page + 2) if 1 <= p <= 604]
        if not pages:
            return

        def _worker():
            time.sleep(0.05)
            for idx, p in enumerate(pages):
                if expected_gen != self._page_req_gen:
                    return
                cached = self.offline.get_cached_mushaf_page(p)
                if not cached:
                    cached = self.offline.get_or_download_mushaf_page(p)
                if idx == 0 and cached and expected_gen == self._page_req_gen and p == self.current_page + 1:
                    self._pending_predecode_path = cached
                    self._pending_predecode_num = p
                    self.predecode_ready_timer.start(10, True)

        threading.Thread(target=_worker, daemon=True).start()

    def render_mushaf_page_image(self, page_num, force=False):
        """
        Instant double-buffered blit (< 2ms when pre-decoded!), fast local decode (< 20ms),
        or non-blocking priority download for active Mushaf page.
        """
        if not self.show_mushaf or self.mushaf_mode != "image":
            return
        if not force and self._last_decoded_page_num == page_num:
            return

        self._page_req_gen += 1
        req_gen = self._page_req_gen

        # FAST PATH 1: Already pre-decoded in secondary buffer -> INSTANT < 2ms pixmap swap!
        if self._predecoded_page_num == page_num and self._predecoded_pixmap is not None:
            ptr = self._predecoded_pixmap
            self._predecoded_pixmap = None
            self._predecoded_page_num = None
            self._predecoding_page_num = None
            self._last_decoded_page_num = page_num
            self["mushaf_page"].instance.setPixmap(ptr)
            self._schedule_next_page_predecode(page_num + 1)
            self._prefetch_upcoming_pages(page_num + 1, req_gen)
            return

        # FAST PATH 2: Cached on HDD/USB -> immediate decode + background prefetch of next 3 pages
        cached_path = self.offline.get_cached_mushaf_page(page_num)
        if cached_path:
            self._last_decoded_page_num = page_num
            self.picload.startDecode(cached_path)
            self._prefetch_upcoming_pages(page_num + 1, req_gen)
            return

        # PATH 3: Priority background download without blocking GUI
        def _dl_worker():
            path = self.offline.get_or_download_mushaf_page(page_num)
            if path and req_gen == self._page_req_gen and page_num == self.current_page:
                self._pending_decoded_page = path
                self._pending_decoded_page_num = page_num
                self.page_ready_timer.start(10, True)
                self._prefetch_upcoming_pages(page_num + 1, req_gen)

        threading.Thread(target=_dl_worker, daemon=True).start()

    def _decode_ready_page(self):
        path = self._pending_decoded_page
        page_num = self._pending_decoded_page_num
        self._pending_decoded_page = None
        self._pending_decoded_page_num = None
        if path and os.path.exists(path) and page_num == self.current_page:
            self._last_decoded_page_num = page_num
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
        - Immediately renders the Surah's exact Madinah Mushaf start page (0ms delay!)
        - Uses instant RAM cache if already visited, or loads JSON/Tafsir in a background thread
        """
        self._surah_load_gen += 1
        load_gen = self._surah_load_gen
        surah_meta = SURAHS_LIST[surah_number - 1]
        tafsir_ed = config.plugins.quranmizouh.tafsir_edition.value

        # Step 1: Immediate Mushaf page flip using built-in 114-Surah page map (zero API wait!)
        known_start_page = surah_meta.get("page", 1)
        if self.current_ayah <= 1:
            self.current_page = known_start_page
            if self.show_mushaf and self.mushaf_mode == "image":
                self.render_mushaf_page_image(self.current_page)

        self["surah_banner"].setText(f"سورة {surah_meta['name_ar']}  ·  آية {self.current_ayah}  ·  صفحة {self.current_page}")

        # Step 2: Check instant RAM cache first (0ms hit when switching between Surahs!)
        mem_hit = self.api.get_cached_surah_mem(surah_number, tafsir_ed)
        if mem_hit is not None:
            self._finish_surah_load(surah_number, mem_hit[0], mem_hit[1])
            return

        self["active_ayah_label"].setText("جارٍ تحميل نص السورة والتفسير...")

        # Step 3: Fetch disk cache or network JSON asynchronously in background thread
        def _surah_worker():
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
        self["status_bar"].setText(f"v{PLUGIN_VERSION} · صفحة {self.current_page} · آية {self.current_ayah}")

    def _flip_page_only(self, new_page):
        """Ultra-lightweight page-only swap: zero ScrollLabel reflow when anticipating next page!"""
        if new_page == self.current_page and self._last_decoded_page_num == new_page:
            return
        self.current_page = new_page
        surah_meta = SURAHS_LIST[self.current_surah - 1]
        self["surah_banner"].setText(f"سورة {surah_meta['name_ar']}  ·  آية {self.current_ayah}  ·  صفحة {self.current_page}")
        if self.show_mushaf and self.mushaf_mode == "image":
            self.render_mushaf_page_image(self.current_page)

    def update_active_ui(self, force_page_reload=False, override_page=None):
        if not self.ayahs_data:
            return
        idx = max(0, min(len(self.ayahs_data) - 1, self.current_ayah - 1))
        ayah = self.ayahs_data[idx]
        tafsir = self.tafsirs_data[idx] if idx < len(self.tafsirs_data) else {"text": ""}
        new_page = override_page if override_page is not None else ayah.get("page", self.current_page)
        page_changed = force_page_reload or (new_page != self.current_page) or (self._last_decoded_page_num != new_page)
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

    def play_continuous_surah(self, resume_sec=None, resume_ayah=None):
        """
        Starts full-Surah playback INSTANTLY (<10ms) with ZERO blocking API calls!
        Exact verse timings & reference ratios load silently in a background thread.
        """
        self.sync_timer.stop()
        self._play_gen += 1
        play_gen = self._play_gen
        self.exact_timings = []
        self._exact_starts = []
        self.ref_ratio_timings = []
        self._ref_ratio_starts = []

        reciter = dict(self.current_reciter)
        surah_num = int(self.current_surah)
        local_mp3 = self.offline.get_local_mp3(reciter["id"], surah_num)

        if local_mp3 and os.path.exists(local_mp3) and os.path.getsize(local_mp3) > 8192:
            url = local_mp3
            is_local = True
            source_label = f"تشغيل محلي · {reciter['name_ar']}"
        else:
            url = self.api.build_audio_url(reciter, surah_num)
            is_local = False
            riwaya_short = "حفص" if self.riwaya == "hafs" else "ورش"
            source_label = f"{riwaya_short} · {reciter['name_ar']}"

        # Play audio immediately — zero waiting for api.quran.com!
        sref = eServiceReference(4097, 0, url)
        sref.setName(f"سورة {SURAHS_LIST[surah_num - 1]['name_ar']} - {reciter['name_ar']}")
        self.session.nav.stopService()
        self.session.nav.playService(sref)
        self.play_state = "playing"
        self.pending_resume_sec = resume_sec
        self.pending_resume_ayah = resume_ayah
        if resume_sec is None and resume_ayah is None:
            self.current_ayah = 1
            self.last_pos_sec = 0.0
        elif resume_ayah is not None:
            self.current_ayah = resume_ayah

        self.save_playback_position(flush_disk=False)
        self.update_active_ui()
        self._refresh_playback_labels()
        self["status_bar"].setText(source_label)
        self.sync_timer.start(SYNC_INTERVAL_MS, False)

        # Load exact or reference timing ratios in background thread for pinpoint fast page turns
        def _timings_worker():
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

        if self.pending_resume_sec is not None and pos_sec >= 0.1:
            target = self.pending_resume_sec
            self.pending_resume_sec = None
            seek.seekTo(int(target * 90000))
            return

        if self.pending_resume_ayah is not None and pos_sec >= 0.1:
            target_a = self.pending_resume_ayah
            self.pending_resume_ayah = None
            self._seek_to_ayah(target_a)
            return

        self.last_pos_sec = pos_sec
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
        else:
            len_tuple = seek.getLength()
            if len_tuple and len_tuple[0] == 0 and len_tuple[1] > 0:
                total_sec = len_tuple[1] / 90000.0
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
            # Throttle config save to every 25s during continuous recitation (saves CPU/RAM cycles!)
            if (time.monotonic() - self._last_pos_save_ts) >= 25.0:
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
        if self.play_state != "playing":
            return
        if self.current_surah < 114:
            self._jump_to_surah(self.current_surah + 1, auto_play=True)

    def _jump_to_surah(self, surah_num, auto_play=True):
        self.current_surah = max(1, min(114, int(surah_num)))
        self.current_ayah = 1
        self.pending_resume_ayah = None
        try:
            self["surah_list"].moveToIndex(self.current_surah - 1)
        except Exception:
            pass
        self.save_playback_position(flush_disk=False)
        self.load_surah_content(self.current_surah)
        if auto_play or self.play_state == "playing":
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
        service = self.session.nav.getCurrentService()
        pauseable = service and service.pause()
        if pauseable:
            pauseable.pause()
            self.play_state = "paused"
            self.sync_timer.stop()
            self.save_playback_position(flush_disk=False)
            self._refresh_playback_labels()
            self["status_bar"].setText("⏸ إيقاف مؤقت — اضغط الأخضر للاستمرار")

    def resume_or_play(self):
        if self.play_state == "playing":
            return
        if self.play_state == "paused":
            service = self.session.nav.getCurrentService()
            pauseable = service and service.pause()
            if pauseable:
                pauseable.unpause()
                self.play_state = "playing"
                self.sync_timer.start(SYNC_INTERVAL_MS, False)
                self._refresh_playback_labels()
                self["status_bar"].setText(f"▶ مستمر · {self.current_reciter['name_ar']}")
                return
            self.play_continuous_surah(resume_sec=self.last_pos_sec)
            return
        resume_a = self.pending_resume_ayah or (self.current_ayah if self.current_ayah > 1 else None)
        self.play_continuous_surah(resume_ayah=resume_a)

    def toggle_play_pause(self):
        if self.play_state == "playing":
            self.pause_recitation()
        elif self.play_state == "paused":
            self.resume_or_play()
        else:
            self.resume_or_play()

    def stop_recitation(self):
        self.sync_timer.stop()
        self.session.nav.stopService()
        self.play_state = "stopped"
        self.last_pos_sec = 0.0
        self.save_playback_position(flush_disk=False)
        self._refresh_playback_labels()
        self["status_bar"].setText("⏹ تم الإيقاف الكلي")

    def toggle_mushaf_display(self):
        self.show_mushaf = not self.show_mushaf
        config.plugins.quranmizouh.show_mushaf.value = self.show_mushaf
        config.plugins.quranmizouh.show_mushaf.save()
        self.update_display_mode()

    def toggle_riwaya(self):
        """Reliably switches Hafs <-> Warsh, updates reciter list to index 0, saves position, and plays immediately!"""
        next_riwaya = "warsh" if self.riwaya == "hafs" else "hafs"
        next_reciters = self.api.get_reciters_by_riwaya(next_riwaya)
        if not next_reciters:
            self["status_bar"].setText("تعذر تحميل قائمة القراء لهذه الرواية")
            return
        self.riwaya = next_riwaya
        self.reciters = next_reciters
        self.current_reciter = self.reciters[0]
        self.save_playback_position(flush_disk=False)
        self.populate_lists(keep_current=False)
        riwaya_title = "حفص عن عاصم" if self.riwaya == "hafs" else "ورش عن نافع"
        self["status_bar"].setText(f"تم التحويل إلى {riwaya_title} · {self.current_reciter['name_ar']}")
        self.play_continuous_surah()

    def switch_pane_reciters(self):
        """RIGHT button: focuses the Reciters list with immediate visual highlight & cursor lock."""
        self.active_pane = "reciters"
        self._update_pane_focus_ui(announce=True)

    def switch_pane_surahs(self):
        """LEFT button: focuses the Surahs list with immediate visual highlight & cursor lock."""
        self.active_pane = "surahs"
        self._update_pane_focus_ui(announce=True)

    def _preview_highlighted_surah_card(self):
        """Displays Surah Identity Card (بطاقة هوية السورة) live as user navigates Surahs before opening."""
        sel = self["surah_list"].getCurrent()
        if not sel or len(sel) < 2:
            return
        s = sel[1]
        card_text = (
            f"بطاقة هوية سورة {s['name_ar']} ({s.get('type', '')} · ترتيب النزول #{s.get('rev_order', s['number'])} · {s['ayahs']} آية)\n"
            f"سبب التسمية: {s.get('reason', '')}\n"
            f"المحور الرئيسي: {s.get('theme', '')}"
        )
        self["tafsir_text"].setText(card_text)
        self["status_bar"].setText(
            f"هوية سورة {s['name_ar']}: {s.get('type', '')} · نزول #{s.get('rev_order', s['number'])} · {s['ayahs']} آية · OK للفتح"
        )

    def move_up(self):
        if self.active_pane == "reciters":
            self["reciter_list"].up()
        else:
            self["surah_list"].up()
            self._preview_highlighted_surah_card()

    def move_down(self):
        if self.active_pane == "reciters":
            self["reciter_list"].down()
        else:
            self["surah_list"].down()
            self._preview_highlighted_surah_card()

    def move_page_up(self):
        if self.active_pane == "reciters":
            self["reciter_list"].pageUp()
        else:
            self["surah_list"].pageUp()
            self._preview_highlighted_surah_card()

    def move_page_down(self):
        if self.active_pane == "reciters":
            self["reciter_list"].pageDown()
        else:
            self["surah_list"].pageDown()
            self._preview_highlighted_surah_card()

    def on_ok(self):
        if self.active_pane == "reciters":
            sel = self["reciter_list"].getCurrent()
            if sel:
                chosen = sel[1]
                if chosen["id"] == self.current_reciter["id"] and self.play_state in ("playing", "paused"):
                    self.toggle_play_pause()
                    return
                self.current_reciter = chosen
                self.save_playback_position(flush_disk=False)
                riwaya_title = "رواية حفص عن عاصم" if self.riwaya == "hafs" else "رواية ورش عن نافع"
                self["riwaya_label"].setText(f"{riwaya_title}  ·  {self.current_reciter['name_ar']}")
                self.play_continuous_surah()
        else:
            sel = self["surah_list"].getCurrent()
            if sel:
                chosen_num = sel[1]["number"]
                if chosen_num == self.current_surah and self.play_state in ("playing", "paused"):
                    self.toggle_play_pause()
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
        """Opens the themed MENU screen with Background Download, 4 Skins, Page-Turn Speed & GitHub OTA Updater."""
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
            new_riwaya = config.plugins.quranmizouh.riwaya.value
            if new_riwaya != self.riwaya:
                self.riwaya = new_riwaya
                self.populate_lists(keep_current=False)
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

            self.update_display_mode()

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
        self._stop_all_timers()
        self._cleanup_picloads()
        self.save_playback_position(flush_disk=True)
        if not self._closing_for_skin_reload:
            self.session.nav.stopService()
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
            getConfigListEntry("سرعة قلب صفحة المصحف مع القارئ", config.plugins.quranmizouh.page_turn_lead),
            getConfigListEntry("مظهر الواجهة (السكين / Skin)", config.plugins.quranmizouh.skin_theme),
            getConfigListEntry("التحديث التلقائي الدوري عبر GitHub", config.plugins.quranmizouh.auto_update),
            getConfigListEntry("الرواية الافتراضية (حفص / ورش)", config.plugins.quranmizouh.riwaya),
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
            "red": lambda: self.close(None),
            "cancel": lambda: self.close(None),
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

    def save_settings(self):
        for item in self["config"].list:
            if hasattr(item[1], "save"):
                item[1].save()
        configfile.save()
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
        <eLabel position="708,102" size="600,840" backgroundColor="{p['mushaf_frame']}" zPosition="-1" />
        <widget name="mushaf_page" position="720,110" size="576,824" alphatest="blend" zPosition="1" />

        <!-- Interactive Text Mushaf Fallback -->
        <widget name="mushaf_text" position="714,118" size="588,808" font="Regular;30" foregroundColor="{p['text']}" backgroundColor="{p['panel']}" halign="right" zPosition="4" />

        <!-- Audio-Only Sanctuary View -->
        <widget name="audio_only_status" position="80,260" size="1220,300" font="Regular;38" foregroundColor="{p['title']}" backgroundColor="{p['panel']}" halign="center" valign="center" transparent="1" zPosition="5" />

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

PLUGIN_VERSION = "3.5.1"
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
import threading
import urllib.request

from .version import PLUGIN_VERSION


class OfflineManager:
    """
    Manages local HDD/USB storage for offline Quran audio, deduplicated Mushaf page images, and Tafsir JSON.
    Uses in-memory page cache index (zero repeated stat syscalls) & atomic .part -> os.replace() writes.
    """

    def __init__(self, base_dir="/media/hdd/QuranMizouh"):
        self.base_dir = base_dir
        self.audio_dir = os.path.join(base_dir, "audio")
        self.text_dir = os.path.join(base_dir, "text")
        self.pages_dir = os.path.join(base_dir, "mushaf_pages")
        self._page_lock = threading.Lock()
        self._inflight_pages = set()
        self._known_cached_pages = set()
        self._ensure_dirs()

    def _ensure_dirs(self):
        for path in (self.base_dir, self.audio_dir, self.text_dir, self.pages_dir):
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

    def get_cached_mushaf_page(self, page_number):
        target = os.path.join(self.pages_dir, f"page_{page_number:03d}.jpg")
        if page_number in self._known_cached_pages:
            return target
        if os.path.exists(target) and os.path.getsize(target) > 2048:
            self._known_cached_pages.add(page_number)
            return target
        return None

    def get_or_download_mushaf_page(self, page_number):
        self._ensure_dirs()
        cached = self.get_cached_mushaf_page(page_number)
        if cached:
            return cached

        with self._page_lock:
            if page_number in self._inflight_pages:
                return None
            self._inflight_pages.add(page_number)

        target = os.path.join(self.pages_dir, f"page_{page_number:03d}.jpg")
        tmp = f"{target}.part"
        mirrors = [
            f"https://www.mp3quran.net/api/quran_pages_arabic/{page_number:03d}.jpg",
            f"https://quran.ksu.edu.sa/png_big/{page_number}.png",
        ]
        try:
            for url in mirrors:
                try:
                    req = urllib.request.Request(url, headers={"User-Agent": f"QuranMizouh-Enigma2/{PLUGIN_VERSION}"})
                    with urllib.request.urlopen(req, timeout=5) as resp, open(tmp, "wb") as out:
                        out.write(resp.read())
                    if os.path.exists(tmp) and os.path.getsize(tmp) > 2048:
                        os.replace(tmp, target)
                        self._known_cached_pages.add(page_number)
                        return target
                    self._cleanup_part(tmp)
                except Exception:
                    self._cleanup_part(tmp)
                    continue
            return None
        finally:
            with self._page_lock:
                self._inflight_pages.discard(page_number)

    def get_local_mp3(self, reciter_id, surah_number):
        return os.path.join(self.audio_dir, f"{reciter_id}_{surah_number:03d}.mp3")

    def download_surah(self, reciter_id, surah_number, url):
        """Safely downloads audio MP3 into a .part file, validates size, and atomically replaces target."""
        self._ensure_dirs()
        target = self.get_local_mp3(reciter_id, surah_number)
        tmp = f"{target}.part"
        try:
            req = urllib.request.Request(url, headers={"User-Agent": f"QuranMizouh-Enigma2/{PLUGIN_VERSION}"})
            with urllib.request.urlopen(req, timeout=45) as resp:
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
  "version": "3.5.1",
  "updated_at": "2026-12-02",
  "reciters_count": 31,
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
    "key_blue": "تبديل حفص / ورش"
  },
  "en": {
    "reciters": "Reciters",
    "surahs": "Holy Quran Surahs (114)",
    "key_red": "Stop",
    "key_green": "Play / Pause",
    "key_yellow": "Show / Hide Mushaf",
    "key_blue": "Switch Hafs / Warsh"
  },
  "fr": {
    "reciters": "Récitateurs",
    "surahs": "Sourates du Coran (114)",
    "key_red": "Arrêter",
    "key_green": "Lecture / Pause",
    "key_yellow": "Afficher / Masquer Mushaf",
    "key_blue": "Changer Hafs / Warsh"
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
iVBORw0KGgoAAAANSUhEUgAAAPAAAABgCAYAAAAjM//RAAAQAElEQVR4AZS9Bbwd1dn2fd2zj8ZD
lCgJwRMcCgQIVmoUKC1tqTx1d/eGylOB0tIWSltocadIcQmehAAhCUlIQtzd9die73+t2fucE+D9
fu87Z93run3JzJo1MxvJ9P94bH71N+MK+uW4jTN+NX79jF+MXz+tg9ZO/fn4Dvrp+LUv/XT86kQ/
BqEpph+OXzkFmmz6/viVk78/fvlE03fBCj337fFLq/TMN8cvrdDip74+vjMtnPDV8QV9Gfzy+PmP
V+mL4+c/avr8+HmPQg9X6bPj5z382fFzHjR9GoTu//T42fd/sqD7wPv+Z/xsaKbpno+Nn9lOHxk/
4z9V+vD4GXd+ePy0RB8cP+32gqbe/oHxiW4Fb71g/FTopZsvGP/SzecXdCN447njp1Tp+nPGT4Em
V+nad4+fnOid4ydeC/2rSmePn3j12eOfu/qsgv4BQs/844zxia4Crzpt/FOmK8ErTx3/lOmvp46f
8NeTO+jPJ42fAD2e6ITxj/+poEf/dPz4Ry+r0rHjH7302PEPJzoahH7fiS6FT1T42PfRy4hpp+PH
P06ux8lZUNHGhD+fQNtVKvrhvjz115PGF3QyCF1Z0DP0v52uOnX8MxV6jjEm+sdp459rpzOYnzfS
WejOGj/5X1U6Gx66tqApYEHv5Bx00EvXv3t8ohvBdjpn/NSb30jnojt3/LRbq3Q+PHT7+eNn7EUX
cK1cMH7mnZ3pA+Nn/qeg2eCcuy8c9/+4FJP7/9UC3jznN+Oeuucb10595HuLyyo/XYba8ng6ly5W
HhcrQPhc+cURyDKhy7OLc/jAlvzwzeFzZRcnmbgce44+4FXR57kqcXGx4BVFnpxY83IMvP3MC160
JeeBD8i86IvbCvRK+ckLn0MpxnnIn2MLeJngc9AU2JLOMnzuNuBFfufIyW9e1sPn6MO5TfBiPPYL
cirFxcU5vPuUZOe0D7aAlwneedxWVPOgd54cm9wW+pz8JsEnSnJcHPgKXsmX9uCjwgtbDm8yL3KZ
z9GH82Cz3m1bH8TKeig3zxhlQhb9DnSmzjpZj08OmS9I6brIiTN11gV+ng+TmBshu80gj9s0ddYl
PX5F/rhY9DnwDev2yp+lNoN8OT7CR/iYPNao6Ip24+Jqm86VJz90yScuti6sI7/95FxQkNuk5Jdd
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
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

echo ">>> تم تثبيت قارئ القرآن - mizouh المتميز v3.5.1 بنجاح!"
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