// expect-error: 'nil' is not compatible with expected argument type 'any Actor'
import Stoic

final class Owner {}

func runOffAnActor(_ slot: TaskSlot<Int, Never>, owner: Owner) {
    slot.run(for: owner) { 1 } deliver: { _, _ in }
}
