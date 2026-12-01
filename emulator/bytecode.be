# bytecode.be – Berry-Datei kompilieren und als Bytecode speichern (Prüfung für build_tapp.sh und geraet.py)
#   cd emulator && berry -g -m mock bytecode.be mock <quelle.be> <ziel.bec>
# Lädt zuerst die Tasmota-Globals des Emulators (tasmota, webclient, ...), sonst meldet der
# Compiler sie als unbekannt. -g: Globals über den Namen ansprechen wie auf dem Gerät.
var _emu, _emu_fopen
compile(_argv[1] + "/emu.be", "file")()
var fn = compile(_argv[2], "file")
var f = open(_argv[3], "wb")
f.savecode(fn)
f.close()
