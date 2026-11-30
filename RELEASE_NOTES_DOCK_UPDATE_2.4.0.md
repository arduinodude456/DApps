# DockUpdate 2.4.0

DockUpdate kann jetzt optional die neueste stabile Version von [Lollipop](https://github.com/arduinodude456/lollipop) installieren.

- Der öffentliche Lollipop-Atom-Feed wird zusammen mit den AppDock-Releases geprüft.
- Nach ausdrücklicher Bestätigung lädt DockUpdate ausschließlich `KoboRoot.tgz` des neuesten numerischen Releases über HTTPS.
- Das gzip-Archiv wird größenbegrenzt und vor dem atomaren Ablegen unter `/mnt/onboard/.kobo/KoboRoot.tgz` geprüft.
- Nach erfolgreichem Ablegen wird das Kobo-Gerät über die KOReader-Geräte-API neu gestartet, damit die Kobo-Update-Installation beginnen kann.

Die Installation bleibt vollständig optional; AppDock-Updates und die bestehenden Installationspfade werden nicht automatisch durch Lollipop ersetzt.
