package main

import (
	"regexp"
	"strings"

	"maunium.net/go/mautrix/bridgev2"
)

const messengerStepPrefix = "fi.mau.meta.messengerlite."

type challenge struct {
	kind    string
	field   string
	channel string
	number  string
	methods map[string]string
}

var channels = map[string]string{
	"Notification on another device": "device",
	"Authentication app":             "totp",
	"Text message":                   "sms",
	"Email":                          "email",
	"WhatsApp":                       "whatsapp",
}

var matchingNumber = regexp.MustCompile(`(?i)\b(?:choose|select|tap|pick) (?:the )?(?:number )?([0-9]{2,3})(?:[.!]|$| (?:on |in |to |from ))`)

func (c *challenge) apply(step *bridgev2.LoginStep) response {
	if step == nil || !strings.HasPrefix(step.StepID, messengerStepPrefix) {
		return failure("unsupported")
	}
	id := strings.TrimPrefix(step.StepID, messengerStepPrefix)
	switch id {
	case "afad_wait":
		if step.Type != bridgev2.LoginStepTypeDisplayAndWait || step.DisplayAndWaitParams == nil {
			return failure("unsupported")
		}
		c.kind = "device"
		c.number = ""
		result := next("device")
		nums := matchingNumber.FindAllStringSubmatch(step.Instructions.Text, 2)
		if len(nums) == 1 {
			c.number = nums[0][1]
			result["number"] = c.number
		}
		return result
	case "recaptcha", "captcha", "google_oauth", "account_selection", "choose_contact_point":
		c.kind = "browser"
		return next("browser")
	case "email_password", "password":
		return failure("credentials")
	}
	if step.Type != bridgev2.LoginStepTypeUserInput || step.UserInputParams == nil || len(step.UserInputParams.Fields) != 1 {
		return failure("unsupported")
	}
	field := step.UserInputParams.Fields[0]
	if id == "mfa_type" && field.ID == "mfatype" && field.Type == bridgev2.LoginInputFieldTypeSelect {
		c.methods = make(map[string]string)
		methods := []string{}
		for _, opt := range field.Options {
			key := channels[opt.Value]
			if key != "" && c.methods[key] == "" {
				methods = append(methods, key)
				c.methods[key] = opt.Value
			}
		}
		if len(methods) == 0 {
			return failure("unsupported")
		}
		c.kind = "method"
		return response{"ok": true, "step": "method", "methods": methods}
	}
	if field.Type != bridgev2.LoginInputFieldType2FACode {
		return failure("unsupported")
	}
	previousChannel := c.channel
	switch id {
	case "totp", "sms", "whatsapp":
		if field.ID != id+"_code" {
			return failure("unsupported")
		}
		c.channel = id
	case "otp_code":
		if field.ID != "otp_code" {
			return failure("unsupported")
		}
		msg := strings.ToLower(step.Instructions.Text)
		switch {
		case strings.Contains(msg, "email"), strings.Contains(msg, "e-mail"), strings.Contains(msg, "@"):
			c.channel = "email"
		case strings.Contains(msg, "sms"), strings.Contains(msg, "text message"):
			c.channel = "sms"
		case strings.Contains(msg, "whatsapp"):
			c.channel = "whatsapp"
		case c.channel != "email" && c.channel != "sms" && c.channel != "whatsapp":
			c.channel = "unknown"
		}
	default:
		return failure("unsupported")
	}
	if c.kind == "code" && c.field == field.ID && c.channel == previousChannel {
		return response{"ok": true, "step": "code", "channel": c.channel, "retry": true}
	}
	c.kind = "code"
	c.field = field.ID
	return response{"ok": true, "step": "code", "channel": c.channel}
}
