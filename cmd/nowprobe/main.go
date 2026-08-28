// cs-nowprobe prints this process's idea of the current time, in milliseconds
// since the Unix epoch, and exits.
//
// It exists for one measurement: whether an external clock injector actually
// reaches a Go program. `date` is a libc program; this is not. Running both
// under the same injector and printing both deltas is the difference between
// reporting a mechanism and assuming one.
package main

import (
	"fmt"
	"time"
)

func main() {
	fmt.Println(time.Now().UnixMilli())
}
