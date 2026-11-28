from typing import Literal

from pydantic import BaseModel, EmailStr, Field


class PasswordResetRequest(BaseModel):
    email: EmailStr


class PasswordResetRequestResult(BaseModel):
    # always true: the response never says whether the email has an account
    sent: bool = True


class PasswordResetCheckResult(BaseModel):
    valid: bool
    email_hint: str = ""


class PasswordResetConfirm(BaseModel):
    token: str = Field(min_length=20, max_length=128)
    # 8 matches the Identity Toolkit passwordPolicyConfig; the Admin SDK's
    # update_user isn't guaranteed to apply that policy, so it's enforced here
    new_password: str = Field(min_length=8, max_length=128)


class PasswordResetConfirmResult(BaseModel):
    updated: bool


class OwnerSendResetRequest(BaseModel):
    role: Literal["employee", "client"]
    profile_id: str = Field(min_length=1, max_length=200)


class OwnerSendResetResult(BaseModel):
    email: str
    email_sent: bool
    # returned so the owner can text the link if the email doesn't arrive
    link: str
