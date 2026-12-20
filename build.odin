package main

import local "./tools/local"
import task "./tools/task"
import "core:os"

main :: proc() {
	if local.child(os.args[1:]) {return}
	code := task.run(#directory, os.args[1:])
	if code != 0 {os.exit(code)}
}
