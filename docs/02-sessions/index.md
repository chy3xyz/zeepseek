# Sessions

Sessions are files in `~/.zeepseek/sessions/`. The program writes one when you send a message, when a reply finishes, and about every 90 seconds while a reply is still streaming and the file is dirty.

On startup it reopens the file named in `~/.zeepseek/last_session.txt`, unless `ZEEPSEEK_NO_AUTO_RESTORE` is set.

`/save` writes immediately. `/sessions` lists files and loads the one you pick. `/load` asks for a path. `/new` starts another file and leaves the previous one where it is.

Notes from `/note` and memory from `/memory` go through the journal under `~/.zeepseek/`.

## Tools

The model can ask to run a tool. Shell commands and writes wait for a confirm modal. Reads, glob, and grep run without asking. `git commit` asks. Before a destructive tool, if `git` is on `PATH`, the working tree is snapshotted in a side repository so you can roll it back.

The sandbox rejects a fixed set of shell fragments (`sudo`, `mkfs`, `dd if=`, command chaining, and similar) before anything runs. On macOS the policy is Seatbelt. On Linux it is Landlock. On Windows it is a job object.

`/sandbox` prints the current policy. `/doctor` checks that the pieces the program expects are present.
