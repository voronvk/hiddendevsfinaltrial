-- listens for R and tells the server (can't read keys on server)

local UserInputService = game:GetService("UserInputService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local regenEvent = ReplicatedStorage:WaitForChild("BlockWorldRegen", 30)
if not regenEvent then
	return
end

local busy = false

UserInputService.InputBegan:Connect(function(input, gameProcessed)
	if gameProcessed then
		return
	end
	if input.KeyCode ~= Enum.KeyCode.R then
		return
	end
	if busy then
		return
	end
	busy = true
	regenEvent:FireServer()
	task.delay(2.5, function()
		busy = false
	end)
end)
