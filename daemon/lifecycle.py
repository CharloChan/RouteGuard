"""Pure decisions: a clock alone never authorizes restoration."""
from dataclasses import dataclass

COOLDOWN_SECONDS = 15
ALLOWED_COOLDOWN_SECONDS = (5, 10, 15, 30)
@dataclass
class Cooldown:
    deadline: float = None
    duration: int = COOLDOWN_SECONDS
    def start(self,now,gate_locked,apps_empty,seconds=None):
        if gate_locked and apps_empty:
            if self.deadline is None:
                dur = self.duration if seconds is None else seconds
                self.deadline=now+dur
        else:self.deadline=None
    def remaining(self,now):return max(0,int(self.deadline-now+.999)) if self.deadline is not None else None
    def may_restore(self,now,gate_locked,apps_empty):
        if not gate_locked or not apps_empty:
            self.deadline=None;return False
        return self.deadline is not None and now>=self.deadline
