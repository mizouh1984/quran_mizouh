# قارئ القرآن - mizouh المتميز (Quran Reader - mizouh)

![Version](https://img.shields.io/badge/Version-v3.5.5-C9A24D?style=for-the-badge)
![Reciters](https://img.shields.io/badge/Reciters-46-16A34A?style=for-the-badge)
![Updated](https://img.shields.io/badge/Updated-2026--12--20-2563EB?style=for-the-badge)
![Enigma2-Plugin](https://img.shields.io/badge/Enigma2--Plugin-Python%203-0F172A?style=for-the-badge)

بلوجن احترافي للقرآن الكريم لأجهزة **Enigma2** (OpenATV / OpenPLi / OpenBH / EGAMI / Pure2 / VTi / DreamOS) مع **أيقونة احترافية مدمجة (plugin.png)**، **أداء فائق بدون أي ثقل عند الانتقال بين السور وإظهار المصحف**، **4 سكينات FullHD مختلفة**، **حزمة IPK جاهزة للمنتديات**، و**تحديث تلقائي جماعي عبر GitHub**.

---

## أبرز المميزات في الإصدار `v3.5.5`

- **المساعد القرآني الذكي (AI Tadabbur & Search)**: بحث دلالي بالمعنى والموضوع (مثل: «آيات عن الصبر عند الابتلاء» أو «قصص الأنبياء في سورة الشعراء») يجلب الآيات مع **أسباب النزول** والفوائد التدبرية.
- **مُصحّح التلاوة واختبار الحفظ للعائلة والأبناء [زر 2 / MENU]**: يعرض بداية الآية ويخفي نهايتها (أو يختبرك في الآية التالية)، وبالضغط على **OK** تُكشف الإجابة وتُسمَع مباشرة بصوت القارئ.
- **دليل التجويد البصري التفاعلي [زر 4 / MENU]**: شريط سفلي يشرح ألوان التجويد الموجودة في الصفحة (الأحمر للمد، الأخضر للغنة، الأزرق للقلقلة، البنفسجي للإدغام، السماوي للإقلاب، العنبري للوقف) مع أمثلة صوتية قصيرة لكل حكم.
- **مقارنة التفاسير جنباً إلى جنب (Split-Screen Tafsir) [زر 1 / MENU]**: عمود أيمن يعرض **التفسير الميسر** وعمود أيسر يعرض **تفسير ابن كثير** أو **تفسير السعدي** مع تمرير متزامن بينهما.
- **بطاقة هوية السورة الفورية**: عند الوقوف على أي سورة في القائمة قبل فتحها تظهر بطاقة تعرض (مكية/مدنية، ترتيب النزول، عدد الآيات، سبب التسمية، والمحور الرئيسي).
- **مؤشر المتشابهات اللفظية للحفاظ 🔗 [زر 3]**: يظهر تلقائياً عند قراءة آية لها نظير متشابه في سورة أخرى لعرض الفروقات والانتقال المباشر.
- **أداء فائق (< 2ms لقلب الصفحات)** + **زر يمين/يسار بين القراء والسور** + **أيقونة بلوجن رسمية (`plugin.png`)** + **حزمة IPK جاهزة للمنتديات** + **46 قارئاً** بروايتي حفص وورش.

---

## التثبيت عبر ملف IPK (للمنتديات و USB)

انقل الملف `enigma2-plugin-extensions-quranmizouh_3.5.5_all.ipk` إلى مجلد `/tmp` على جهاز Enigma2 ثم نفّذ:

```sh
opkg install --force-overwrite /tmp/enigma2-plugin-extensions-quranmizouh_3.5.5_all.ipk
```

## أمر التثبيت بسطر واحد للزبائن (Telnet / SSH)

```sh
wget -q --no-check-certificate "https://raw.githubusercontent.com/mizouh1984/quran_mizouh/main/install_quran_mizouh_allinone.sh" -O - | /bin/sh
```

---

## ملفات المستودع للتحديث الجماعي عبر GitHub

- `version.json`
- `enigma2-plugin-extensions-quranmizouh.tar.gz`
- `enigma2-plugin-extensions-quranmizouh_3.5.5_all.ipk`
- `reciters_feed.json`
- `install_quran_mizouh_allinone.sh`
- `README.md`
