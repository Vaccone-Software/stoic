// expect-error: requires that 'OwnClock' conform to 'ContentEvidence'
import Stoic

let tomorrow = Moment.stamped().deriving { $0 + .seconds(86_400) }
