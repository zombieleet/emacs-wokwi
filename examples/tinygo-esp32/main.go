// A blink-and-read demo sized for the Emacs circuit view: the LED gives
// the canvas something to animate, and the button gives it something to
// click.
package main

import (
	"machine"
	"time"
)

const (
	ledPin    = machine.GPIO2
	buttonPin = machine.GPIO4
)

func main() {
	led := ledPin
	led.Configure(machine.PinConfig{Mode: machine.PinOutput})

	button := buttonPin
	button.Configure(machine.PinConfig{Mode: machine.PinInputPullup})

	on := false
	for {
		on = !on
		if on {
			led.High()
		} else {
			led.Low()
		}

		// The button wires to ground, so a press reads low.
		if !button.Get() {
			println("button pressed")
		}
		println("led:", on)

		time.Sleep(500 * time.Millisecond)
	}
}
