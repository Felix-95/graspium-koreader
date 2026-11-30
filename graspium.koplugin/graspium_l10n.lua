--[[
graspium.koplugin: translations.

Copyright (C) 2026 Graspium
SPDX-License-Identifier: AGPL-3.0-or-later

This program is free software: you can redistribute it and/or modify it under the terms of the
GNU Affero General Public License as published by the Free Software Foundation, either version 3
of the License, or (at your option) any later version. It is distributed WITHOUT ANY WARRANTY.
See the LICENSE file in this folder.

Every user-facing string goes through `_()`, exactly like KOReader's own gettext, so the strings
can be extracted with xgettext later. Lookup order:
  1. the German table below when KOReader's UI language is German,
  2. KOReader's gettext catalog (returns the English text when it has no translation).
A plugin-owned .po/.mo catalog (as assistant.koplugin ships) is the next step once there are more
languages; for one language a table is cheaper and has no build step.
]]

local ok_gt, gettext = pcall(require, "gettext")
if not ok_gt or type(gettext) ~= "table" and type(gettext) ~= "function" then
    gettext = nil
end

local de = {
    ["Graspium"] = "Graspium",
    ["Connect to Graspium…"] = "Mit Graspium verbinden…",
    ["Connect to Graspium"] = "Mit Graspium verbinden",
    ["Open graspium.com > Settings > KOReader on your phone or computer.\nType the 8-character code shown there:"] =
        "Öffne graspium.com > Einstellungen > KOReader auf Handy oder Computer.\nGib den 8-stelligen Code ein, der dort steht:",
    ["Cancel"] = "Abbrechen",
    ["Connect"] = "Verbinden",
    ["Close"] = "Schließen",
    ["That does not look like a Graspium code. It has 8 letters and digits, for example K7M2Q9XA."] =
        "Das sieht nicht nach einem Graspium-Code aus. Er hat 8 Buchstaben und Ziffern, zum Beispiel K7M2Q9XA.",
    ["Connecting…"] = "Verbinde…",
    ["Connected to Graspium as %1"] = "Mit Graspium verbunden als %1",
    ["Connected as %1"] = "Verbunden als %1",
    ["Disconnect"] = "Trennen",
    ["Disconnect this reader from Graspium?"] = "Diesen Reader von Graspium trennen?",
    ["Disconnected from Graspium"] = "Von Graspium getrennt",
    ["Account: %1\nPlan: %2\nQuestions left today: %3"] = "Konto: %1\nTarif: %2\nFragen heute noch: %3",
    ["unlimited"] = "unbegrenzt",
    ["Ask Graspium"] = "Graspium fragen",
    ["Explain this"] = "Erklär das",
    ["Ask a question…"] = "Eine Frage stellen…",
    ["Ask about this book…"] = "Frage zu diesem Buch…",
    ["Your question about this book"] = "Deine Frage zu diesem Buch",
    ["Your question about the selected text"] = "Deine Frage zum markierten Text",
    ["Ask"] = "Fragen",
    ["Please type a question"] = "Bitte gib eine Frage ein",
    ["The story so far"] = "Die Geschichte bis hier",
    ["Settings"] = "Einstellungen",
    ["Sync highlights automatically"] = "Markierungen automatisch synchronisieren",
    ["Server address"] = "Server-Adresse",
    ["Server address…"] = "Server-Adresse…",
    ["Leave this at https://graspium.com unless you test a development server."] =
        "Lass hier https://graspium.com stehen, außer du testest einen Entwicklungsserver.",
    ["Save"] = "Speichern",
    ["Server address changed. Connect again with a new code."] =
        "Server-Adresse geändert. Verbinde dich mit einem neuen Code neu.",
    ["What is sent to Graspium"] = "Was an Graspium gesendet wird",
    ["Connect this reader to Graspium first: Graspium > Connect to Graspium…"] =
        "Verbinde diesen Reader zuerst mit Graspium: Graspium > Mit Graspium verbinden…",
    ["Open a book first"] = "Öffne zuerst ein Buch",
    ["Asking Graspium…\n\nThis can take up to a minute. Tap to cancel."] =
        "Frage Graspium…\n\nDas kann bis zu einer Minute dauern. Tippen zum Abbrechen.",
    ["Graspium explains"] = "Graspium erklärt",
    ["Graspium answers"] = "Graspium antwortet",
    ["Save as note"] = "Als Notiz speichern",
    ["Saved as a note on the highlight"] = "Als Notiz an der Markierung gespeichert",
    ["The selection is gone, so the note could not be saved."] =
        "Die Auswahl ist nicht mehr da, die Notiz konnte nicht gespeichert werden.",
    ["Graspium does not have “%1” yet.\n\nSend this book to Graspium? The unchanged file (%2) is uploaded to your Graspium library, then your question is answered."] =
        "Graspium hat „%1“ noch nicht.\n\nDieses Buch an Graspium senden? Die unveränderte Datei (%2) wird in deine Graspium-Bibliothek hochgeladen, danach wird deine Frage beantwortet.",
    ["Send book"] = "Buch senden",
    ["Graspium does not have this book yet, and the file (%1) is larger than the reader can send (30 MB at most). Add the book on graspium.com, then ask again."] =
        "Graspium hat dieses Buch noch nicht, und die Datei (%1) ist größer, als der Reader senden kann (höchstens 30 MB). Füge das Buch auf graspium.com hinzu und frag dann noch einmal.",
    ["Graspium does not have this book yet, and the reader can only send EPUB files. Add the book on graspium.com, then ask again."] =
        "Graspium hat dieses Buch noch nicht, und der Reader kann nur EPUB-Dateien senden. Füge das Buch auf graspium.com hinzu und frag dann noch einmal.",
    ["Sending the book to Graspium… %1 %\n\nTap to cancel."] = "Sende das Buch an Graspium… %1 %\n\nTippen zum Abbrechen.",
    ["Graspium is reading “%1”…\n\nThis can take a few minutes. Tap to stop waiting."] =
        "Graspium liest „%1“…\n\nDas kann ein paar Minuten dauern. Tippen, um nicht mehr zu warten.",
    ["Graspium is still preparing this book. Ask again in a few minutes."] =
        "Graspium bereitet dieses Buch noch vor. Frag in ein paar Minuten noch einmal.",
    ["Cancelled"] = "Abgebrochen",
    ["Syncing highlights…\n\nTap to cancel."] = "Synchronisiere Markierungen…\n\nTippen zum Abbrechen.",
    ["Highlights synced.\nSent: %1\nDeleted on Graspium: %2\nReceived from Graspium: %3"] =
        "Markierungen synchronisiert.\nGesendet: %1\nAuf Graspium gelöscht: %2\nVon Graspium erhalten: %3",
    ["Skipped %1 highlight(s) from Graspium: the text could not be found in this book."] =
        "%1 Markierung(en) von Graspium übersprungen: der Text wurde in diesem Buch nicht gefunden.",
    ["PDF highlights are not synced yet (%1 skipped)."] = "PDF-Markierungen werden noch nicht synchronisiert (%1 übersprungen).",
    ["Graspium updated %1 highlight(s)."] = "Graspium hat %1 Markierung(en) aktualisiert.",
    ["Could not reach Graspium. Check that Wi-Fi is on and try again."] =
        "Graspium ist nicht erreichbar. Prüfe, ob WLAN an ist, und versuch es noch einmal.",
    ["Graspium took too long to answer. Please try again."] =
        "Graspium hat zu lange gebraucht. Bitte versuch es noch einmal.",
    ["This reader is no longer connected to Graspium. Connect it again with a new code."] =
        "Dieser Reader ist nicht mehr mit Graspium verbunden. Verbinde ihn mit einem neuen Code neu.",
    ["That code did not work. Codes are valid for 10 minutes and only once."] =
        "Der Code hat nicht funktioniert. Codes gelten 10 Minuten und nur einmal.",
    ["Graspium does not have this book yet"] = "Graspium hat dieses Buch noch nicht",
    ["Graspium is still preparing this book. Try again in a minute."] =
        "Graspium bereitet dieses Buch noch vor. Versuch es in einer Minute noch einmal.",
    ["You have reached your Graspium limit for now"] = "Du hast dein Graspium-Limit für jetzt erreicht",
    ["Too many requests. Wait a moment and try again."] = "Zu viele Anfragen. Warte kurz und versuch es noch einmal.",
    ["This book file is too large to send from the reader (30 MB at most)"] = "Diese Buchdatei ist zu groß, um sie vom Reader zu senden (höchstens 30 MB)",
    ["Graspium could not understand the request"] = "Graspium konnte die Anfrage nicht verstehen",
    ["Graspium had a problem answering. Please try again later."] =
        "Graspium hatte ein Problem beim Antworten. Bitte versuch es später noch einmal.",
    ["Graspium sent an answer the plugin could not read"] =
        "Graspium hat eine Antwort geschickt, die das Plugin nicht lesen konnte",
    ["Graspium answered with an empty text"] = "Graspium hat mit einem leeren Text geantwortet",
    ["Question"] = "Frage",
    ["A highlight sync is already running. Try again in a moment."] =
        "Markierungen werden gerade schon synchronisiert. Versuch es gleich noch einmal.",
    ["%1 more highlight(s) from Graspium follow with the next sync."] =
        "%1 weitere Markierung(en) aus Graspium kommen mit der nächsten Synchronisierung.",
    ["Graspium could not answer right now. Please try again later."] =
        "Graspium konnte gerade nicht antworten. Bitte versuch es später noch einmal.",
    -- 0.2.0
    ["Graspium on your e-reader: connect with one code, and your Graspium books, your reading position and your highlights sync by themselves. Ask about the book you are reading: explain a passage, answer a question, or recap the story so far, without spoilers past your position."] =
        "Graspium auf deinem E-Reader: mit einem Code verbinden, und deine Graspium-Bücher, deine Leseposition und deine Markierungen synchronisieren sich von selbst. Frag zu dem Buch, das du gerade liest: eine Stelle erklären lassen, eine Frage stellen oder die bisherige Handlung zusammenfassen, ohne Spoiler über deine Position hinaus.",
    ["While the reader is connected, this plugin talks only to the server address in its settings (https://graspium.com unless you changed it), over https with a checked certificate, and sends:\n\n- Pairing: the code you typed, the reader model (for example \"Kobo_spaBW\") and the plugin version.\n- Every request: the pairing token, and KOReader's standard User-Agent (KOReader version, reader model, OS).\n- For the book you open: its fingerprint (KOReader's partial MD5, the same value KOReader's progress sync uses), and your position (percent, page, page count, position marker; for a position sent later, how many seconds ago you were there).\n- Asking: the selected text and/or your typed question, the mode, and the UI language.\n- Highlight sync: for each highlight in the book its text, note, chapter, position markers, page, colour and dates, plus which ones you deleted.\n- Sending a book: the unchanged EPUB file with its title, authors and file size, only after you agreed (for this book, or \"Always send books I open\").\n\nDownloading your Graspium books sends nothing but the request. Nothing else: no reading statistics, no other files. Opening a book while connected always sends its fingerprint, so the plugin knows whether Graspium has it; every other automatic part can be turned off in Graspium > Settings."] =
        "Solange der Reader verbunden ist, spricht dieses Plugin nur mit der Server-Adresse aus seinen Einstellungen (https://graspium.com, wenn du sie nicht geändert hast), über https mit geprüftem Zertifikat, und sendet:\n\n- Verbinden: den eingegebenen Code, das Reader-Modell (zum Beispiel \"Kobo_spaBW\") und die Plugin-Version.\n- Bei jeder Anfrage: das Verbindungs-Token und den üblichen User-Agent von KOReader (KOReader-Version, Reader-Modell, Betriebssystem).\n- Für das geöffnete Buch: seinen Fingerabdruck (KOReaders partielles MD5, derselbe Wert wie bei KOReaders Fortschritts-Sync) und deine Position (Prozent, Seite, Seitenzahl, Positionsmarke; bei einer später gesendeten Position, vor wie vielen Sekunden du dort warst).\n- Beim Fragen: den markierten Text und/oder deine Frage, die Art der Anfrage und die Sprache der Oberfläche.\n- Beim Markierungs-Sync: zu jeder Markierung im Buch Text, Notiz, Kapitel, Positionsmarken, Seite, Farbe und Datum, außerdem welche du gelöscht hast.\n- Beim Senden eines Buchs: die unveränderte EPUB-Datei mit Titel, Autoren und Dateigröße, nur wenn du zugestimmt hast (für dieses Buch oder mit \"Bücher, die ich öffne, immer senden\").\n\nBeim Herunterladen deiner Graspium-Bücher wird nur die Anfrage gesendet. Sonst nichts: keine Lesestatistik, keine anderen Dateien. Beim Öffnen eines Buchs wird, solange der Reader verbunden ist, immer sein Fingerabdruck gesendet, damit das Plugin weiß, ob Graspium das Buch hat; alles andere Automatische lässt sich unter Graspium > Einstellungen ausschalten.",
    ["Highlights: %1"] = "Markierungen: %1",
    ["%1 book(s) not downloaded: not enough free space."] = "%1 Buch/Bücher nicht heruntergeladen: zu wenig freier Speicher.",
    ["never"] = "nie",
    ["Books: %1 downloaded, %2 already on this reader"] = "Bücher: %1 heruntergeladen, %2 schon auf diesem Reader",
    ["Sync now"] = "Jetzt synchronisieren",
    ["Reading position: up to date"] = "Leseposition: aktuell",
    ["Last sync %1 · %2 books · %3 highlights"] = "Letzter Sync %1 · %2 Bücher · %3 Markierungen",
    ["Sends your reading position and highlights, moves to where you read in Graspium, and downloads your new Graspium books."] =
        "Sendet deine Leseposition und Markierungen, springt dorthin, wo du in Graspium gelesen hast, und lädt deine neuen Graspium-Bücher herunter.",
    ["Download my Graspium books automatically"] = "Meine Graspium-Bücher automatisch herunterladen",
    ["New books in your Graspium library are downloaded into the download folder when the reader is online. Books you delete in Graspium stay on the reader."] =
        "Neue Bücher in deiner Graspium-Bibliothek werden in den Download-Ordner geladen, wenn der Reader online ist. Bücher, die du in Graspium löschst, bleiben auf dem Reader.",
    ["Download folder: %1"] = "Download-Ordner: %1",
    ["Sync reading position"] = "Leseposition synchronisieren",
    ["Sends your position when you close the book, before sleep and while you read, and moves to where you read in Graspium when you open the book or wake the reader. When KOReader's own progress sync runs automatically, it carries the position instead."] =
        "Sendet deine Position beim Schließen des Buchs, vor dem Ruhezustand und während du liest, und springt beim Öffnen des Buchs oder Aufwecken des Readers dorthin, wo du in Graspium gelesen hast. Wenn KOReaders eigener Fortschritts-Sync automatisch läuft, übernimmt der die Position.",
    ["Ask before jumping"] = "Vor dem Springen fragen",
    ["Ask before moving to a later page you read in Graspium. Off: move there and show a short message; KOReader's “Go back to previous location” returns."] =
        "Fragen, bevor zu einer späteren Seite gesprungen wird, die du in Graspium gelesen hast. Aus: dorthin springen und kurz Bescheid geben; KOReaders „Zurück zur vorherigen Position“ führt zurück.",
    ["On opening a book, a few seconds after you make, change or delete a highlight or note, on closing the book and before sleep."] = "Beim Öffnen eines Buchs, ein paar Sekunden nachdem du eine Markierung oder Notiz anlegst, änderst oder löschst, beim Schließen des Buchs und vor dem Ruhezustand.",
    ["Turn Wi-Fi on to sync"] = "WLAN zum Synchronisieren einschalten",
    ["When you close a book or the reader goes to sleep while Wi-Fi is off and there is something to send, turn Wi-Fi on for a few seconds, send it, and turn Wi-Fi off again."] =
        "Wenn du ein Buch schließt oder der Reader in den Ruhezustand geht, WLAN aus ist und etwas zu senden ist: WLAN für ein paar Sekunden einschalten, senden und wieder ausschalten.",
    ["Always send books I open"] = "Bücher, die ich öffne, immer senden",
    ["Off: the first time you open a book Graspium does not have, the plugin asks before sending it. On: such books are sent without asking."] =
        "Aus: Wenn du zum ersten Mal ein Buch öffnest, das Graspium nicht hat, fragt das Plugin, bevor es gesendet wird. An: solche Bücher werden ohne Nachfrage gesendet.",
    ["Reading position: KOReader's progress sync"] = "Leseposition: KOReaders Fortschritts-Sync",
    ["Reading position: Graspium plugin"] = "Leseposition: Graspium-Plugin",
    ["Reading position: off"] = "Leseposition: aus",
    ["Waiting to be sent: %1 book(s)"] = "Wartet auf das Senden: %1 Buch/Bücher",
    ["Your Graspium books are downloaded into this folder. Books already there stay where they are."] =
        "Deine Graspium-Bücher werden in diesen Ordner geladen. Bücher, die schon woanders liegen, bleiben, wo sie sind.",
    ["Please type a full path that starts with /"] = "Bitte gib einen vollständigen Pfad ein, der mit / beginnt",
    ["Reading position: moved to page %1, where you read in Graspium"] = "Leseposition: zu Seite %1 gesprungen, wo du in Graspium gelesen hast",
    ["Graspium does not have “%1” yet.\n\nSend this book (%2) to your Graspium library? Then you can ask about it, and your reading position and highlights sync with Graspium."] =
        "Graspium hat „%1“ noch nicht.\n\nDieses Buch (%2) an deine Graspium-Bibliothek senden? Dann kannst du dazu fragen, und Leseposition und Markierungen synchronisieren sich mit Graspium.",
    ["Not this book"] = "Dieses Buch nicht",
    ["Sent “%1” to Graspium"] = "„%1“ an Graspium gesendet",
    ["Go there"] = "Dorthin",
    ["Moved to page %1, where you read in Graspium"] = "Zu Seite %1 gesprungen, wo du in Graspium gelesen hast",
    ["You read further in Graspium: page %1 of %2.\n\nGo there?"] = "In Graspium hast du weiter gelesen: Seite %1 von %2.\n\nDorthin springen?",
    ["Stay here"] = "Hier bleiben",
    ["%1 new book(s) from Graspium in %2"] = "%1 neue(s) Buch/Bücher von Graspium in %2",
    ["Syncing with Graspium…"] = "Synchronisiere mit Graspium…",
    ["Reading position: could not be synced"] = "Leseposition: konnte nicht synchronisiert werden",
    ["Books: %1"] = "Bücher: %1",
    ["%1 more book(s) follow with the next sync."] = "%1 weitere(s) Buch/Bücher kommen mit der nächsten Synchronisierung.",
    ["Download folder"] = "Download-Ordner",
    -- Pairing with a QR code, and the plugin download that arrives paired (0.4.0)
    ["Connect to Graspium\n\nShow a QR code and scan it with a phone signed in to Graspium. Or type a code from graspium.com > Settings > KOReader."] =
        "Mit Graspium verbinden\n\nZeig einen QR-Code und scanne ihn mit einem Handy, auf dem du bei Graspium angemeldet bist. Oder gib einen Code von graspium.com > Einstellungen > KOReader ein.",
    ["Show a QR code"] = "QR-Code zeigen",
    ["Type a code"] = "Code eingeben",
    ["Scan this QR code with your phone and approve the reader there.\n\nNo camera? Open %1 and enter this code:\n%2\n\nThe code works for 10 minutes. Tap here to cancel."] =
        "Scanne diesen QR-Code mit deinem Handy und bestätige den Reader dort.\n\nKeine Kamera? Öffne %1 und gib diesen Code ein:\n%2\n\nDer Code gilt 10 Minuten. Zum Abbrechen hier tippen.",
    ["Waiting for you to approve this reader on your phone."] = "Warte darauf, dass du den Reader auf dem Handy bestätigst.",
    ["Checking a little less often."] = "Prüfe etwas seltener.",
    ["Connecting was refused on your phone. Nothing was connected."] = "Das Verbinden wurde auf dem Handy abgelehnt. Es wurde nichts verbunden.",
    ["This QR code has expired. Start again with a new one."] = "Dieser QR-Code ist abgelaufen. Starte mit einem neuen.",
    ["This plugin download cannot connect any more. Connect with a QR code or a code from Graspium, Settings > KOReader."] =
        "Dieser Plugin-Download kann sich nicht mehr verbinden. Verbinde dich mit einem QR-Code oder einem Code aus Graspium, Einstellungen > KOReader.",
}

local function current_lang()
    if gettext and type(gettext) == "table" and type(gettext.current_lang) == "string" then
        return gettext.current_lang
    end
    return "C"
end

local L = {}
L.de = de

function L.lang()
    return current_lang()
end

setmetatable(L, {
    __call = function(_, msgid)
        if current_lang():sub(1, 2) == "de" and de[msgid] then return de[msgid] end
        if gettext then
            local ok, s = pcall(gettext, msgid)
            if ok and type(s) == "string" then return s end
        end
        return msgid
    end,
})

return L
