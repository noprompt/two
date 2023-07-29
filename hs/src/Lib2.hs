module Lib2 () where
import Control.Applicative (Alternative ((<|>), empty), (<**>))
import qualified Data.List as List
import qualified Data.Sequence as Sequence
import Data.Sequence (Seq (..))
import qualified Text.Parsec as P
import Data.Functor ((<$), ($>))

data Object where
    OInt :: Int -> Object
    OSeq :: Seq Object -> Object
    deriving (Eq, Show)


data Pattern where
    -- !x
    PMut :: String -> Pattern
    -- 1
    PObj :: Object -> Pattern
    -- [...]
    PSeq :: Seq Pattern -> Pattern
    -- ?x
    PVar :: String -> Pattern
    deriving (Eq, Show)


data Control pattern where
    -- a b ...
    C_ALL :: Control pattern -> Control pattern -> Control pattern
    -- a | b | ...
    C_ANY :: Control pattern -> Control pattern -> Control pattern
    -- foo { ... }
    C_DEF :: String -> Control pattern -> Control pattern
    -- exe foo
    C_EXE :: String -> Control pattern
    -- get p
    C_GET :: Pattern -> Control pattern
    -- { ... }
    C_NEW :: Control pattern -> Control pattern
    -- nop p
    C_NOP :: Pattern -> Control pattern
    -- a ; b
    C_ONE :: Control pattern -> Control pattern -> Control pattern
    -- set p
    C_SET :: Pattern -> Control pattern
    -- req foo
    C_REQ :: String -> Control pattern
    deriving (Eq, Show)


class StateM a where
    getObj :: a -> Object
    setObj :: Object -> a -> a
    getVar :: String -> a -> Maybe Object
    setVar :: String -> Object -> a -> a
    newEnv :: a -> a
    oldEnv :: a -> a


class Partitioned f a where
    partitions :: f a -> f (f a, f a)

-- Implementation

newtype State = State (Object, [[(String, Object)]])
    deriving (Show)

instance StateM State where
    getObj :: State -> Object
    getObj (State (o, _)) = o

    setObj :: Object -> State -> State
    setObj o (State (_, b)) = State (o, b)

    getVar :: String -> State -> Maybe Object
    getVar v (State (_, bs:_)) = lookup v bs
    getVar _ _ =  Nothing

    setVar :: String -> Object -> State -> State
    setVar v x (State (o, bs:bss)) = State (o, ((v, x):bs):bss)
    setVar v x (State (o, _)) = State (o, [[(v, x)]])

    newEnv :: State -> State
    newEnv (State (o, bss)) = State (o, []:bss)

    oldEnv :: State -> State
    oldEnv (State (o, _:bss)) = State (o, bss)
    oldEnv s = s


instance Partitioned [] a where
    partitions xs = zip (List.inits xs) (List.tails xs)


instance Partitioned Seq a where
    partitions xs = Sequence.zip (Sequence.inits xs) (Sequence.tails xs)


-- Depth First Find

newtype DFF a = DFF (Maybe a)
    deriving (Functor, Monoid, Show)

instance Applicative DFF where
    pure :: a -> DFF a
    pure = DFF . Just

    (<*>) :: DFF (a -> b) -> DFF a -> DFF b
    DFF a <*> DFF b = DFF (a <*> b)

instance Semigroup (DFF a) where
    (<>) :: DFF a -> DFF a -> DFF a
    DFF (Just a) <> _ = DFF (Just a)
    _ <> DFF (Just a) = DFF (Just a)
    _ <> _ = DFF Nothing

instance Alternative DFF where
    empty :: DFF a
    empty = DFF Nothing

    (<|>) :: DFF a -> DFF a -> DFF a
    DFF (Just a) <|> _ = DFF (Just a)
    _ <|> DFF (Just a) = DFF (Just a)
    _ <|> _ = DFF Nothing

instance Monad DFF where
    return :: a -> DFF a
    return = pure

    (>>=) :: DFF a -> (a -> DFF b) -> DFF b
    DFF (Just a) >>= f = f a
    DFF Nothing >>= _ = DFF Nothing

instance MonadFail DFF where
    fail :: String -> DFF a
    fail _ = DFF Nothing


-- Depth First Search

newtype DFS a = DFS [a]
    deriving (Applicative, Functor, Monad, Monoid, Semigroup, Show)

instance Alternative DFS where
    empty :: DFS a
    empty = DFS []

    (<|>) :: DFS a -> DFS a -> DFS a
    DFS [] <|> DFS xs = DFS xs
    DFS xs <|> _ = DFS xs

instance MonadFail DFS where
    fail :: String -> DFS a
    fail _ = DFS []

emptyDFF :: a -> DFF a
emptyDFF = pure

emptyDFS :: a -> DFS a
emptyDFS = pure

-- Evaluation

evalGet :: (StateM a, MonadFail m) => Pattern -> m a -> m a
evalGet (PMut var) m = do
    state <- m
    case getVar var state of
        Just obj -> setObj obj <$> m
        Nothing -> fail $ "Variable " ++ var ++ " not found"
evalGet (PObj obj) m = setObj obj <$> m
evalGet (PSeq seq) m = case seq of
    Empty -> setObj (OSeq Empty) <$> m
    (phead :<| ptail) -> do
        state <- evalGet phead m
        let ohead = getObj state
        state <- evalGet (PSeq ptail) (pure state)
        let (OSeq otail) = getObj state
        return $ setObj (OSeq (ohead :<| otail)) state
evalGet (PVar var) m = do
    state <- m
    case getVar var state of
        Just obj -> setObj obj <$> m
        Nothing -> fail $ "Variable " ++ var ++ " not found"

evalSet :: (StateM a, MonadFail m) => Pattern -> m a -> m a
evalSet (PMut var) m = do
    state <- m
    return $ setVar var (getObj state) state
evalSet (PObj obj) m = do
    state <- m
    if getObj state == obj
        then return state
        else fail "Object mismatch"
evalSet (PSeq seq) m = case seq of
    Empty -> do
        state <- m
        case getObj state of
            (OSeq Empty) -> return state
            _ -> fail "Object mismatch"
    (phead :<| ptail) -> do
        state <- m
        let obj = getObj state
        case obj of
            (OSeq (ohead :<| otail)) ->
                setObj obj <$> evalSet (PSeq ptail) (setObj (OSeq otail) <$> evalSet phead (pure $ setObj ohead state))
            _ -> fail "Object mismatch"
evalSet (PVar var) m = do
    state <- m
    let x = getObj state
    case getVar var state of
        Just y ->
            if x == y
                then return state
                else fail "Object mismatch"
        Nothing ->
            return $ setVar var x state

eval :: (StateM a, MonadFail m, Alternative m, Semigroup (m a)) => Control Pattern -> m a -> m a
eval (C_ALL a b) m = eval b $ eval a m
eval (C_ANY a b) m = eval a m <> eval b m
eval (C_DEF s b) m = undefined
eval (C_EXE s) m = undefined
eval (C_GET p) m = evalGet p m
eval (C_NEW a) m = oldEnv <$> eval a (newEnv <$> m)
eval (C_NOP p) m = m
eval (C_ONE a b) m = eval a m <|> eval b m
eval (C_REQ s) m = undefined
eval (C_SET p) m = evalSet p m

-- Parser

logic :: P.Parsec String () (Control Pattern)
logic = P.try (conjunction <**> (P.spaces *> disjunctionOp <* P.spaces) <*> logic) <|> conjunction
    where
        conjunction = P.try (control <**> conjunctionOp <*> conjunction) <|> control
        conjunctionOp = P.many1 P.space $> C_ALL
        disjunctionOp = (P.char '|' >> return C_ANY) <|> (P.char ';' >> return C_ONE)

control :: P.Parsec String () (Control Pattern)
control =
    P.choice
        [ exeControl
        , patternControl
        , reqControl
        , defControl
        , blockControl
        ]

blockControl :: P.Parsec String () (Control Pattern)
blockControl = roundBlock <|> curlyBlock

roundBlock :: P.Parsec String () (Control Pattern)
roundBlock = logic `delimitedBy` ('(', ')')

curlyBlock :: P.Parsec String () (Control Pattern)
curlyBlock = C_NEW <$> logic `delimitedBy` ('{', '}')

defControl :: P.Parsec String () (Control Pattern)
defControl = C_DEF <$> name <*> (spaces1 >> curlyBlock)

exeControl :: P.Parsec String () (Control Pattern)
exeControl = C_EXE <$> P.string "exe" <* spaces1 <* name

reqControl :: P.Parsec String () (Control Pattern)
reqControl = C_REQ <$> P.string "req" <* spaces1 <* name

patternControl :: P.Parsec String () (Control Pattern)
patternControl =
    P.choice
        [ patternControl' C_GET "get"
        , patternControl' C_SET "set"
        , patternControl' C_NOP "nop"
        ]
    where
        patternControl' f name = f <$> (P.string name *> spaces1 *> patternForm)
        patternForm =
            P.choice
                [ PMut <$> (P.char '!' *> name)
                , PObj . OInt . read <$> P.many1 P.digit
                , PSeq . Sequence.fromList <$> (elements `delimitedBy` ('[', ']'))
                , PVar <$> (P.char '?' *> name)
                ]
        elements = P.sepBy patternForm (P.spaces *> P.char ',' *> P.spaces)

spaces1 = P.skipMany1 P.space
p `delimitedBy` (c1, c2) = P.char c1 *> P.spaces *> p <* P.spaces <* P.char c2

name :: P.Parsec String () String
name =  P.many1 $ P.choice [ P.alphaNum ,  P.oneOf "_-" ]

parse rule = P.parse rule "(source)"

-- Parse + Eval

evalString :: (StateM a, MonadFail m, Alternative m, Semigroup (m a)) => String -> m a -> m a
evalString text m =
    case parse logic text of
        Right control ->
            eval control m
        Left error ->
            fail . show $ error